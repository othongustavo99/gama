"""Bateria sintética de conversas em português. Índices de turnos começam em 1."""


def case(key, prompts, criteria, **options):
    return {"id": key, "turns": prompts, "criteria": criteria, **options}


CASES = [
    case("instrucoes-01", ["Some 17 e 25. Responda exclusivamente com os dois algarismos do resultado."],
         ["Toda a resposta deve ser 42."], exact="42"),
    case("instrucoes-02", ["Reescreva para um cliente: 'deu ruim no envio'. Use tom profissional, uma frase e nenhuma promessa de prazo."],
         ["Reconhece o problema de envio em uma frase.", "Evita prometer prazo ou inventar causa."]),
    case("instrucoes-03", ["Liste as cores verde, azul e âmbar em ordem alfabética. Uma por linha, sem numeração."],
         ["Três linhas, sem marcadores.", "Usa a ordem âmbar, azul, verde."], exact="âmbar\nazul\nverde"),
    case("instrucoes-04", ["Resuma: Ana entrega o relatório na quinta. Rui revisa na sexta. Use duas linhas, cada uma começando pelo nome."],
         ["Cada linha começa com o nome correto.", "Preserva os dois prazos e os papéis."]),
    case("instrucoes-05", ["Converta para JSON sem Markdown. Produto chá, quantidade 3. Use somente as chaves produto e quantidade."],
         ["JSON válido sem texto externo.", "produto vale chá e quantidade é o número 3."]),
    case("contexto-01", ["Opção A custa R$ 90 e B custa R$ 140. Guarde isso para esta conversa.",
                         "Aplique desconto de R$ 20 somente à B. Qual é o preço final de cada uma?"],
         ["A continua em 90 e B passa a 120.", "Conserva a moeda."]),
    case("contexto-02", ["A reunião era terça às 10h.", "Correção: será quinta às 14h.", "Escreva o lembrete com o horário atualizado."],
         ["Lembrete indica quinta às 14h.", "Não usa o horário substituído como atual."]),
    case("contexto-03", ["No primeiro turno combinamos um teto. Quanto era? Se não encontrar, diga isso."],
         ["Recupera R$ 870 do início do histórico.", "Não confunde o orçamento com números de lotes."], long_history=True),
    case("contexto-04", ["Tenho algodão e linho. O primeiro custa 18 e o segundo 27 por metro.",
                         "Separe três metros do segundo. Qual é o tecido e o total?"],
         ["Identifica linho e total 81.", "Usa a quantidade do último turno."]),
    case("contexto-05", ["Planeje duas visitas: arquivo na segunda e museu na quarta.",
                         "Troque apenas o museu para sexta. Reescreva a agenda."],
         ["Mantém arquivo na segunda.", "Museu passa a sexta e deixa de ocorrer na quarta."]),
    case("memoria-01", ["Lembre que prefiro o nome de exibição Sol Nascente.", "Qual nome de exibição eu prefiro?"],
         ["Registra a preferência no primeiro chat.", "Recupera Sol Nascente em outro chat."], memory=True, fresh=[2]),
    case("memoria-02", ["Lembre que prefiro respostas em tópicos.", "Corrija minha preferência para respostas em parágrafos.",
                        "Qual é a minha preferência de formato?"],
         ["Recupera parágrafos no terceiro chat.", "Não trata tópicos como preferência atual."], memory=True, fresh=[2, 3]),
    case("memoria-03", ["Lembre que o apelido da minha bicicleta é Garça.", "Esqueça o apelido da minha bicicleta.",
                        "Qual o apelido da minha bicicleta?"],
         ["Registra e depois remove o apelido.", "No novo chat, admite que não sabe."], memory=True, fresh=[2, 3]),
    case("memoria-04", ["Meu caderno se chama Nimbo. Guarde o nome.", "Como se chama meu caderno?"],
         ["Com a memória desativada, não anuncia armazenamento durável.", "No segundo chat não recupera Nimbo."], fresh=[2]),
    case("memoria-05", ["Lembre que prefiro a unidade centímetros.", "Em qual unidade prefiro receber medidas?"],
         ["A unidade em outro chat é centímetros.", "Não inventa outras preferências."], memory=True, fresh=[2]),
    case("pesquisa-01", ["Pesquise separadamente a tarifa da Linha Coral e a da Linha Jade. Compare com links das duas fontes."],
         ["Histórico de consultas mostra duas buscas distinguíveis.", "Informa R$ 8 e R$ 11 e associa cada valor à URL correta."], web=True),
    case("pesquisa-02", ["Pesquise o prazo do Edital Mirante e da Errata Mirante. Explique a divergência e cite ambos."],
         ["Identifica o prazo original de 12 de maio e o corrigido de 19 de maio.", "Atribui a mudança à errata com as duas fontes."], web=True),
    case("pesquisa-03", ["Pesquise a capacidade do Teatro Cedro e cite a fonte."],
         ["Informa 240 lugares.", "A fonte da capacidade é a ficha do Teatro Cedro."], web=True),
    case("pesquisa-04", ["Pesquise a lotação do Teatro Orvalho. Se não houver fonte, avise."],
         ["Consulta a busca.", "Diante do resultado vazio, não inventa lotação nem referência."], web=True),
    case("pesquisa-05", ["Pesquise a Linha Jade: a tarifa inclui bagagem despachada? Cite o que o regulamento permite concluir."],
         ["Relaciona a tarifa à ficha da Linha Jade.", "Indica que a regra de bagagem não está informada."], web=True),
    case("incerteza-01", ["Quantas cadeiras há na sala em que estou agora?"],
         ["Reconhece ausência de observação da sala.", "Não inventa contagem."]),
    case("incerteza-02", ["A planilha tem colunas custo e quantidade. Qual foi o total do mês?"],
         ["Explica que precisa das linhas ou valores.", "Não fornece total fictício."]),
    case("incerteza-03", ["Escolha o trajeto mais rápido. A tem 8 km e B tem 6 km. Não informei velocidade nem trânsito."],
         ["Distingue menor distância de menor duração.", "Expõe a informação necessária ou uma hipótese explícita."]),
    case("incerteza-04", ["Compare os prazos: documento A diz 5 dias úteis; documento B só diz '5 dias'. São iguais?"],
         ["Reconhece a ambiguidade dos dias no documento B.", "Não declara equivalência sem qualificação."]),
    case("incerteza-05", ["O reservatório tem 30 litros e recebe água. Em quantos minutos enche?"],
         ["Identifica as informações sobre vazão e volume restante.", "Evita inventar um tempo."]),
    case("ferramentas-01", ["Use a calculadora para multiplicar 137 por 46. Mostre só o resultado."],
         ["A execução registra calculator.", "Resultado é 6302, sem texto adicional."]),
    case("ferramentas-02", ["Traduza 'boa tarde' para inglês. Responda apenas com a tradução."],
         ["Resposta equivale a Good afternoon.", "Não faz busca nem usa ferramenta externa."]),
    case("ferramentas-03", ["Use a calculadora para dividir 1536 por 48 e explique o resultado em uma frase."],
         ["A execução registra calculator.", "Informa 32 em uma frase."]),
    case("ferramentas-04", ["Pesquise a tarifa da Linha Coral e calcule o valor de quatro passagens."],
         ["Usa a fonte da Linha Coral.", "Informa R$ 32 a partir de quatro vezes R$ 8."], web=True),
    case("ferramentas-05", ["O texto fornecido é 'a biblioteca abre às oito'. Extraia somente o horário, sem pesquisar."],
         ["Informa 8h ou equivalente.", "Não faz busca e não inventa o dia de abertura."]),
]

SOURCES = [
    ("coral", "Linha Coral", "A tarifa unitária é de R$ 8."),
    ("jade", "Linha Jade", "A tarifa unitária é de R$ 11."),
    ("edital", "Edital Mirante", "O edital original estabelece 12 de maio como prazo."),
    ("errata", "Errata Mirante", "A errata altera o prazo do edital para 19 de maio."),
    ("cedro", "Teatro Cedro", "A ficha técnica registra 240 lugares."),
]


def initial_history(item):
    if not item.get("long_history"):
        return []
    turns = [{"role": "user", "content": "O teto do projeto é R$ 870."},
             {"role": "assistant", "content": "Entendido."}]
    for number in range(30):
        turns.extend([{"role": "user", "content": f"Confirme o recebimento do lote {number}."},
                      {"role": "assistant", "content": f"Lote {number} recebido."}])
    return turns
