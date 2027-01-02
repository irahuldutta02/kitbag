import KitbagCore

extension WritingRequest {
  init(instruction: String, typed: String = "", context: WritingContext, draft: String = "", preferences: String = "") {
    self.init(
      instruction: instruction, typed: typed, app: context.appName, window: context.windowTitle,
      selection: context.selection, before: context.textBefore, after: context.textAfter, draft: draft,
      preferences: preferences, screenshot: context.screenshot)
  }
}
