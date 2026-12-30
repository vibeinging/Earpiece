#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum HotkeyAction {
    ToggleStealthHud,
    ToggleRecording,
    QuickNote,
    GlobalSearch,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HotkeySpec {
    pub accelerator: &'static str,
    pub action: HotkeyAction,
}

pub fn default_hotkeys() -> Vec<HotkeySpec> {
    use HotkeyAction::*;
    [
        ("Alt+Control+E", ToggleStealthHud),
        ("Alt+Control+R", ToggleRecording),
        ("Alt+Control+N", QuickNote),
        ("Control+K", GlobalSearch),
    ]
    .into_iter()
    .map(|(accelerator, action)| HotkeySpec {
        accelerator,
        action,
    })
    .collect()
}

#[test]
fn each_action_has_a_unique_binding() {
    let keys = default_hotkeys();
    assert_eq!(keys.len(), 4);
    for (i, key) in keys.iter().enumerate() {
        assert!(keys[..i]
            .iter()
            .all(|prev| prev.action != key.action && prev.accelerator != key.accelerator));
    }
    assert_eq!(keys[0].accelerator, "Alt+Control+E");
    assert_eq!(keys[0].action, HotkeyAction::ToggleStealthHud);
}
