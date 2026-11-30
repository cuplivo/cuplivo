import 'dart:async';

/// One-off commands the chat shell listens for.
///
/// A command is a *verb the page performs*, not a piece of state: the sender
/// says what should happen once and forgets it, so nothing here needs a reset.
/// The global-search pair is the fork's (the drawer's search lives on the same
/// bus as the shell's tabs); the rest is upstream's.
enum ChatAction {
  newTopic,
  toggleLeftPanelAssistants,
  toggleLeftPanelTopics,
  focusInput,
  openHistory,
  switchModel,
  openSearch,
  enterGlobalSearch,
  exitGlobalSearch,
}

/// A destination that carries data, where a bare [ChatAction] would not.
sealed class ChatNavigationAction {
  const ChatNavigationAction();
}

final class PrefillChatImage extends ChatNavigationAction {
  const PrefillChatImage(this.path);
  final String path;
}

final class OpenCreationArtwork extends ChatNavigationAction {
  const OpenCreationArtwork(this.itemId);
  final String itemId;
}

final class OpenConversationMessage extends ChatNavigationAction {
  const OpenConversationMessage(
    this.conversationId,
    this.messageId, {
    this.selectVersion = false,
  });
  final bool selectVersion;
  final String conversationId, messageId;
}

class ChatActionBus {
  ChatActionBus._();
  static final ChatActionBus instance = ChatActionBus._();

  final _controller = StreamController<ChatAction>.broadcast();
  final _navigationController =
      StreamController<ChatNavigationAction>.broadcast();
  Stream<ChatAction> get stream => _controller.stream;
  Stream<ChatNavigationAction> get navigationStream =>
      _navigationController.stream;
  void fire(ChatAction action) => _controller.add(action);
  void fireNavigation(ChatNavigationAction action) =>
      _navigationController.add(action);
  void dispose() {
    _controller.close();
    _navigationController.close();
  }
}
