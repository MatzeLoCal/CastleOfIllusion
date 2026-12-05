import Foundation

/// Key-press hints fade out after `seconds` (the user's request, 2026-12-05).
///
/// The game shows an on-screen message through `UIMessageTriggerRouterComponent::SendTriggerMessage`,
/// and each message carries a `FadeTimer`. When it is above 0, the prompt controller counts it down
/// and then fades the prompt out over a second (`UIPromptControllerComponent::CheckAndFadePrompts`).
/// The tutorial hints (`$str_tutorial_…`, such as "Press [Space] to jump") and the cutscene skip
/// prompt (`$str_presstoskip`) were authored with 0. So the original shows a hint until Mickey
/// leaves its area, and the skip prompt for the whole cutscene.
///
/// The port gives those messages a `FadeTimer` of `seconds` as they are sent; the game's own timer
/// and fade do the rest. A timer the data sets is kept. Menu button bars, the title screen,
/// interaction prompts (paintings, statues), stage names and pickups are unchanged.
enum PromptTimeOut {
    static let seconds: Float = 30

    /// `UIMessageTriggerRouterComponent::TriggerMessageType` (0x5C bytes): +0x04 TypeID, +0x08
    /// PromptID, +0x0C Message (`oz::HashString`: the hash, then the text as a std::string, which
    /// is one pointer to the characters), +0x1C FadeTimer.
    static func adjust(_ message: UInt32) {
        guard Guest.rf(message + 0x1C) <= 0 else { return }
        let characters = Guest.r32(message + 0x10)
        guard characters != 0 else { return }
        var name = Substring(String(cString: coi_str(characters)))
        if name.hasPrefix("$") { name = name.dropFirst() }
        guard name.hasPrefix("str_tutorial_") || name == "str_presstoskip" else { return }
        Guest.wf(message + 0x1C, seconds)
        LogOnce.log("prompt-timeout-\(name)", "Prompts: \(name) fades after \(Int(seconds)) s")
    }
}

/// The hook for `oz::UIMessageTriggerRouterComponent::SendTriggerMessage(Entity*, TriggerMessageType*)`
/// (arguments: this, the entity, the message).
@_cdecl("coi_hook_SendTriggerMessage")
func coiHookSendTriggerMessage(_ cpu: UnsafeMutablePointer<coi_cpu>?) {
    let message = GuestCall(cpu)[2]
    if message != 0 { PromptTimeOut.adjust(message) }
    coi_hook_SendTriggerMessage_original(cpu)
}
