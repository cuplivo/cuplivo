import 'chat_input_data.dart';

/// One turn waiting to land in a conversation, in queue order.
///
/// There is one queue per conversation and it is a plain FIFO: a message the user
/// queued takes its turn in the order it arrived. Nothing decides *whether* to
/// deliver at the moment of arrival — that is the queue's job, and it only ever
/// looks at the head.
sealed class QueuedTurn {
  const QueuedTurn(this.conversationId);

  final String conversationId;
}

/// A message the user sent while the conversation was busy.
final class QueuedUserInput extends QueuedTurn {
  const QueuedUserInput(super.conversationId, this.input);

  final ChatInputData input;
}
