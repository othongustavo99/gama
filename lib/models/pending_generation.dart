typedef PendingGeneration = ({
  String conversation,
  String? attempt,
  bool cancel,
  String status,
});

extension GenerationRecoveryState on PendingGeneration {
  bool get terminal => const {
    'completed',
    'cancelled',
    'interrupted',
    'failed',
    'unavailable',
  }.contains(status);

  String get description => switch (status) {
    'completed' => 'Resposta recuperada no histórico.',
    'cancelled' => 'O servidor confirmou o cancelamento.',
    'interrupted' =>
      'O servidor perdeu contato com a geração. Confira o texto salvo.',
    'failed' => 'A geração falhou no servidor.',
    'unavailable' => 'A geração terminou. Esta versão da resposta está indisponível no histórico.',
    _ when cancel => 'Cancelamento pendente de confirmação pelo servidor.',
    'running' => 'O servidor ainda está preparando a resposta.',
    'unconfirmed' =>
      'O servidor deixou de atualizar esta geração. Aguardando confirmação.',
    'unknown' => 'O servidor ainda não localizou esta tentativa.',
    'offline' => 'Aguardando conexão para conferir a geração.',
    _ => 'Conferindo a última geração…',
  };

  PendingGeneration withStatus(String value, {bool? cancelRequested}) => (
    conversation: conversation,
    attempt: attempt,
    cancel: cancelRequested ?? cancel,
    status: value,
  );
}
