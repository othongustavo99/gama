"""Image workshop: real preprocessing and mocked provider calls (no billing)."""
import asyncio
import base64
import importlib
import io
import json
from unittest.mock import AsyncMock, patch
import httpx
import pytest
from PIL import Image
from app.core import image_gen as gen
from app.core import media_prompt_director as director
from app.core.image_analyzer import preprocessor as prep
from app.models import ChatImage, ChatMessage, ChatRequest
route = importlib.import_module('app.routes.chat')
NEW_PROMPTS = [
 'Uma mulher na praia, o vento nela fazendo o cabelo voar',
 'Retrato de um velho pescador, luz suave, adicione rugas',
 'Cidade futurista à noite, melhore os detalhes dos prédios',
 'Dragão azul com asas, torne as escamas brilhantes',
 'Um quarto aconchegante, deixe a luz mais quente',
]

def image_bytes(size=(300,500), mode='RGBA'):
 image=Image.new(mode,size,(20,40,60,0) if mode=='RGBA' else (20,40,60))
 stream=io.BytesIO(); image.save(stream,'PNG'); return stream.getvalue()

@pytest.mark.parametrize('prompt',NEW_PROMPTS)
def test_nominal_creation(prompt):
 assert not gen.is_contextual_image_followup(prompt)
 assert route._office_media_action('oficina_imagem',prompt,has_images=False,has_video=False)=='generate'

@pytest.mark.parametrize('prompt',['faz mais escuro','faz mais claro','troca a cor do fundo','outra versão','mais escuro','mais claro','por favor, menos detalhado','Deixa mais clean e elegante'])
def test_followups(prompt):
 assert gen.is_contextual_image_followup(prompt)

def test_ratio_priority_and_portrait():
 assert gen.parse_image_aspect_ratio('Faça um retrato de uma mulher sorrindo')=='1:1'
 assert gen.select_image_aspect_ratio('4:3','vertical',True)=='4:3'
 assert gen.select_image_aspect_ratio(None,'vertical',True)=='9:16'
 assert gen.select_image_aspect_ratio(None,'edite esta imagem',True)=='auto_ref'
 assert gen.select_image_aspect_ratio(None,'retrato de um homem',False)=='1:1'
 assert gen.closest_aspect_ratio(900,1600)=='9:16'
 for ratio in gen.SUPPORTED_ASPECT_RATIOS:
  w,h=map(int,gen.fallback_image_size(gen.DEFAULT_IMAGE_MODEL,ratio).split('x'))
  assert w%16==h%16==0
  assert abs(w/h-int(ratio.split(':')[0])/int(ratio.split(':')[1]))<.001

def test_alpha_and_resolution():
 prepared=prep.prepare_for_edit(image_bytes((1800,2000)),'transparent.png')
 assert (prepared.width,prepared.height)==(1800,2000)
 assert prepared.mime=='image/png'
 assert Image.open(io.BytesIO(base64.b64decode(prepared.data))).getpixel((0,0))[3]==0
 assert prepared.output_bytes<=prep.MAX_OUTPUT_BYTES
 resized=prep.prepare_for_edit(image_bytes((3000,1500),'RGB'),'wide.png')
 assert (resized.width,resized.height)==(2048,1024)
 assert resized.mime=='image/jpeg'

def test_palette_and_byte_limits():
 image=Image.new('P',(10,10),0); stream=io.BytesIO(); image.save(stream,'PNG',transparency=0)
 prepared=prep.prepare_for_edit(stream.getvalue(),'palette.png')
 assert prepared.mime=='image/png'
 assert Image.open(io.BytesIO(base64.b64decode(prepared.data))).getpixel((0,0))[3]==0
 with patch.object(prep,'MAX_INPUT_BYTES',1):
  with pytest.raises(ValueError): prep.prepare_for_edit(stream.getvalue(),'large.png')
 with pytest.raises((ValueError,OSError)): prep.prepare_for_edit(b'bad','invalid.png')

def run_provider(handler,*,refs=None,ratio='1:1'):
 async def run():
  real_client=httpx.AsyncClient
  with (patch.object(gen.settings,'PROVIDER','openrouter'),patch.object(gen.settings,'OPENROUTER_API_KEY','test-only'),
   patch.object(gen.httpx,'AsyncClient',side_effect=lambda **kw:real_client(transport=httpx.MockTransport(handler),**kw)),
   patch.object(gen,'reserve_budget',return_value=None),patch.object(gen,'release_budget'),patch.object(gen,'record_usage'),
   patch.object(gen.asyncio,'sleep',new=AsyncMock())):
   return await gen.generate_image('An exact prompt '*40,aspect_ratio=ratio,reference_images=refs)
 return asyncio.run(run())

@pytest.mark.parametrize('count',[2,3])
def test_all_references_and_auto(count):
 payloads=[]
 def handler(request):
  payloads.append(json.loads(request.content)); return httpx.Response(200,json={'data':[{'b64_json':'aGVsbG8='}]})
 refs=[{'name':str(i),'data':base64.b64encode(image_bytes((900,1600))).decode()} for i in range(count)]
 result=run_provider(handler,refs=refs,ratio='auto_ref')
 assert result['ok'] and result['aspect_ratio']=='9:16'
 assert len(payloads[0]['input_references'])==count
 assert len(result['prompt'])>200
 assert payloads[0]['input_references'][0]['image_url']['url'].startswith('data:image/png;base64,')

def test_reference_limit():
 result=run_provider(lambda _:pytest.fail('No network call expected'),refs=[{}]*4)
 assert not result['ok'] and '3 imagens' in result['error']

@pytest.mark.parametrize('status',[429,502,503,504,401])
def test_transient_retry(status):
 calls=[]
 def handler(request):
  calls.append(request)
  return httpx.Response(status,text='User not found' if status==401 else 'busy') if len(calls)==1 else httpx.Response(200,json={'data':[{'b64_json':'aGVsbG8='}]})
 assert run_provider(handler)['ok']; assert len(calls)==2

def test_no_timeout_retry():
 calls=[]
 def handler(request):
  calls.append(request); raise httpx.ReadTimeout('already accepted?',request=request)
 assert not run_provider(handler)['ok']; assert len(calls)==1

def test_bounded_retry():
 calls=[]
 def handler(request):
  calls.append(request); return httpx.Response(503,text='busy')
 assert not run_provider(handler)['ok']; assert len(calls)==2

def test_fallback_orientation():
 payloads=[]
 def handler(request):
  payloads.append((request.url.path,json.loads(request.content)))
  return httpx.Response(404) if len(payloads)==1 else httpx.Response(200,json={'data':[{'b64_json':'aGVsbG8='}]})
 assert run_provider(handler,ratio='9:16')['ok']
 assert payloads[1][0].endswith('/images/generations') and payloads[1][1]['size']=='864x1536'

def test_director_usage_and_prompt():
 async def run():
  real_client=httpx.AsyncClient
  def handler(request):
   return httpx.Response(200,json={'id':'test-gen','usage':{'cost':.001},'choices':[{'message':{'content':'Formas simples e espaço negativo.'}}]})
  with (patch.object(director.settings,'PROVIDER','openrouter'),patch.object(director.settings,'OPENROUTER_API_KEY','test-only'),
   patch.object(director.settings,'GAMA_MEDIA_PROMPT_DIRECTOR_ENABLED',True),patch.object(director.settings,'GAMA_MEDIA_PROMPT_DIRECTOR_MODEL','test-director'),
   patch.object(director.httpx,'AsyncClient',side_effect=lambda **kw:real_client(transport=httpx.MockTransport(handler),**kw)),
   patch.object(director,'owner',return_value='test-user'),patch.object(director,'reserve_budget',return_value='hold'),
   patch.object(director,'release_budget') as release,patch.object(director,'record_usage') as usage):
   result=await director.refine_media_brief('Um jardim',kind='image')
  assert result=='Um jardim\n\nFormas simples e espaço negativo.'
  assert usage.call_args.kwargs['usage']['cost']==.001
  release.assert_called_once_with('hold')
 asyncio.run(run())

def test_improve_skips_director_and_returns_full_prompt():
 async def run():
  prompt='Melhore a qualidade desta imagem preservando rostos e texto'
  request=ChatRequest(model='test',chat_mode='oficina_imagem',image_style='Neon/Cyberpunk',messages=[ChatMessage(role='user',content=prompt)],images=[ChatImage(data=base64.b64encode(image_bytes()).decode())],auto_memory=False,plugins={'memory':False,'web_search':False,'image_gen':True})
  generated={'ok':True,'base64':'aGVsbG8=','mime':'image/png','model':'fake'}
  with (patch.object(route.app_settings,'AGENT_TOOLS_ENABLED',False),patch.object(route.app_settings,'IMAGE_GEN_ENABLED',True),
   patch.object(route.gama,'build_messages',new=AsyncMock(return_value=([{'role':'user','content':prompt}],None,None,[]))),
   patch.object(route,'generate_image',new=AsyncMock(return_value=generated)) as generate,patch.object(route,'refine_media_brief',new=AsyncMock()) as refine,
   patch.object(route,'consume_daily_media_quota'),patch.object(route,'reserve_feature',return_value=None),patch.object(route,'finalize_feature'),patch.object(route,'schedule_summary_refresh')):
   response=await route.chat(request,user_id='test-image-improve'); events=[]
   async for chunk in response.body_iterator:
    events.extend(json.loads(line) for line in chunk.splitlines() if line.strip())
  refine.assert_not_awaited(); generate.assert_awaited_once()
  assert generate.await_args.kwargs['aspect_ratio']=='auto_ref'
  used_prompt=generate.await_args.args[0]
  assert 'same subject, faces, text, composition and colors' in used_prompt
  assert 'Neon/Cyberpunk' not in used_prompt
  image_events=[event['gama_meta']['image'] for event in events if (event.get('gama_meta') or {}).get('image')]
  assert image_events[0]['prompt']==used_prompt and len(image_events[0]['prompt'])>200
 asyncio.run(run())
@pytest.mark.parametrize('prompt', NEW_PROMPTS)
def test_new_brief_does_not_merge_previous_prompt(prompt):
 async def run():
  request=ChatRequest(model='test',chat_mode='oficina_imagem',messages=[ChatMessage(role='user',content=prompt)],auto_memory=False,plugins={'memory':False,'web_search':False,'image_gen':True})
  events=[]
  async def refine(text,**kwargs):
   await asyncio.sleep(.01)  # Simulate provider I/O so the stream consumer can receive queued phases.
   assert any((event.get('gama_meta') or {}).get('phase')=='generating_image' for event in events)
   return text+'\n\nDireção final.'
  generated={'ok':True,'base64':'aGVsbG8=','mime':'image/png','model':'fake'}
  with (patch.object(route.app_settings,'AGENT_TOOLS_ENABLED',False),patch.object(route.app_settings,'IMAGE_GEN_ENABLED',True),
   patch.object(route.gama,'build_messages',new=AsyncMock(return_value=([{'role':'user','content':prompt}],None,None,[]))),
   patch.object(route,'generate_image',new=AsyncMock(return_value=generated)) as generate,patch.object(route,'refine_media_brief',new=refine),
   patch.object(route,'load_session',return_value={'last_image_request':{'prompt':'OLD BRIEF THAT MUST NOT LEAK'}}),patch.object(route,'save_session'),
   patch.object(route,'consume_daily_media_quota'),patch.object(route,'reserve_feature',return_value=None),patch.object(route,'finalize_feature'),patch.object(route,'schedule_summary_refresh')):
   response=await route.chat(request,user_id='test-new-brief')
   async for chunk in response.body_iterator:
    events.extend(json.loads(line) for line in chunk.splitlines() if line.strip())
  generate.assert_awaited_once()
  assert 'OLD BRIEF' not in generate.await_args.args[0]
  assert 'Direção final.' in generate.await_args.args[0]
  assert generate.await_args.kwargs['reference_images'] is None
 asyncio.run(run())
