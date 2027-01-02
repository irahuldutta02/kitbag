//! Everything in System Settings, for the launcher. macOS keeps the words its own search uses inside
//! each settings page, so reading those finds the same things, in the user's language.

use std::{fs, path::Path};

use plist::{Dictionary, Value};

const PAGES: &str = "/System/Library/ExtensionKit/Extensions";

/// A settings page, or one thing on it.
#[derive(Clone, Debug)]
pub struct MacSetting {
    pub title: String,
    /// The page it is on; the same as `title` for the page itself.
    pub page: String,
    pub keywords: String,
    /// Opens System Settings at the right place.
    pub url: String,
    /// The page's bundle, for its icon. Empty if it has none.
    pub icon: String,
    pub is_page: bool,
}

/// Pages that only show in special cases, or not at all.
const LEFT_OUT: &[&str] = &[
    "com.apple.FollowUpSettings.FollowUpSettingsExtension",
    "com.apple.Coverage-Settings.extension",
    "com.apple.HeadphoneSettings",
    "com.apple.Home.PrivacySettingsExtension",
    "com.apple.ClassKit-Settings.extension",
    "com.apple.Classroom-Settings.extension",
    "com.apple.CD-DVD-Settings.extension",
    "com.apple.Touch-Settings.extension",
    "com.apple.SecurityImprovements-Settings.extension",
];

/// Words and things on the pages for which macOS keeps no search words.
/// Page, other words for the page, then each thing on it with its own other words.
type Extra = (&'static str, &'static str, &'static [(&'static str, &'static str)]);
const EXTRAS: &[Extra] = &[
    (
        "com.apple.Desktop-Settings.extension",
        "dock windows",
        &[
            ("Dock size and position", "magnification left bottom right"),
            ("Automatically hide the Dock", "show autohide"),
            ("Hot Corners", "screen corner"),
            ("Mission Control", "spaces expose"),
            ("Stage Manager", "windows"),
            ("Desktop widgets", "iphone"),
            ("Window tiling", "snap drag edge margins"),
            ("Default web browser", "safari chrome firefox"),
        ],
    ),
    (
        "com.apple.Wallpaper-Settings.extension",
        "background picture desktop image",
        &[("Screen Saver", "idle screensaver")],
    ),
    ("com.apple.wifi-settings-extension", "wifi wireless internet network", &[("Known Wi-Fi networks", "forget password join")]),
    (
        "com.apple.Trackpad-Settings.extension",
        "touchpad click",
        &[
            ("Tap to click", "trackpad"),
            ("Natural scrolling", "direction trackpad reverse"),
            ("Trackpad gestures", "swipe pinch zoom"),
            ("Trackpad tracking speed", "pointer cursor"),
            ("Force Click and haptic feedback", "pressure"),
        ],
    ),
    (
        "com.apple.Mouse-Settings.extension",
        "pointer",
        &[("Mouse tracking speed", "pointer cursor acceleration"), ("Mouse scroll direction", "natural scrolling reverse")],
    ),
    (
        "com.apple.Notifications-Settings.extension",
        "alerts banners badges",
        &[("Notification previews", "show hide lock screen"), ("App notifications", "allow banners sounds badges")],
    ),
    ("com.apple.Focus-Settings.extension", "concentrate silence", &[("Do Not Disturb", "dnd silence quiet")]),
    (
        "com.apple.ControlCenter-Settings.extension",
        "menu bar icons",
        &[
            ("Battery percentage in the menu bar", "show battery"),
            ("Clock in the menu bar", "time date seconds"),
            ("Automatically hide the menu bar", "show autohide"),
        ],
    ),
    (
        "com.apple.Software-Update-Settings.extension",
        "macos upgrade version",
        &[("Automatic updates", "install security"), ("Check for updates", "macos new version")],
    ),
    ("com.apple.settings.Storage", "disk space free clean full", &[]),
    (
        "com.apple.Touch-ID-Settings.extension",
        "fingerprint",
        &[
            ("Change login password", "passcode"),
            ("Add a fingerprint", "touch id"),
            ("Unlock with Apple Watch", ""),
        ],
    ),
    (
        "com.apple.Localization-Settings.extension",
        "translate locale",
        &[
            ("Preferred languages", "system language"),
            ("Region and date format", "country calendar number"),
            ("Temperature unit", "celsius fahrenheit"),
            ("First day of week", "calendar monday sunday"),
        ],
    ),
    ("com.apple.Internet-Accounts-Settings.extension", "mail calendar contacts google exchange", &[]),
    ("com.apple.Family-Settings.extension", "sharing children parental", &[]),
    ("com.apple.Time-Machine-Settings.extension", "backup restore", &[]),
    ("com.apple.Startup-Disk-Settings.extension", "boot", &[]),
    ("com.apple.NetworkExtensionSettingsUI.NESettingsUIExtension", "virtual private network", &[]),
    ("com.apple.Profiles-Settings.extension", "mdm profiles configuration", &[]),
    ("com.apple.Game-Controller-Settings.extension", "gamepad playstation xbox", &[]),
    ("com.apple.systempreferences.GeneralSettings", "", &[]),
];

/// The folders macOS may keep a language in: "en-IN" is in `en_IN` or `en`, and "zh-Hans-CN" in `zh_CN`.
fn folders(languages: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for language in languages.iter().map(String::as_str).chain(["en"]) {
        let parts: Vec<&str> = language.split(['-', '_']).collect();
        let base = parts[0];
        if base == "zh" {
            let traditional = parts.iter().any(|p| ["Hant", "TW", "HK", "MO"].contains(p));
            out.extend(parts.contains(&"HK").then(|| "zh_HK".into()));
            out.push(if traditional { "zh_TW" } else { "zh_CN" }.into());
        } else {
            out.extend(parts.iter().skip(1).filter(|p| p.len() < 4).map(|region| format!("{base}_{region}")));
            out.push(base.into());
        }
    }
    out
}

fn dictionary(path: &Path) -> Option<Dictionary> {
    Value::from_file(path).ok()?.into_dictionary()
}

fn text<'a>(d: &'a Dictionary, key: &str) -> Option<&'a str> {
    d.get(key)?.as_string().map(str::trim).filter(|s| !s.is_empty())
}

/// Every page and everything on it that macOS's own search knows.
pub fn read(languages: &[String]) -> Vec<MacSetting> {
    let folders = folders(languages);
    let mut paths: Vec<_> = fs::read_dir(PAGES).into_iter().flatten().flatten().map(|e| e.path()).collect();
    paths.sort();
    paths.iter().filter(|p| p.extension().is_some_and(|e| e == "appex")).filter_map(|p| page(p, &folders)).flatten().collect()
}

fn page(bundle: &Path, folders: &[String]) -> Option<Vec<MacSetting>> {
    let info = dictionary(&bundle.join("Contents/Info.plist"))?;
    let attributes = info.get("EXAppExtensionAttributes")?.as_dictionary()?;
    if text(attributes, "EXExtensionPointIdentifier")? != "com.apple.Settings.extension.ui" {
        return None;
    }
    let id = text(&info, "CFBundleIdentifier")?;
    if LEFT_OUT.contains(&id) {
        return None;
    }
    let resources = bundle.join("Contents/Resources");
    let names = dictionary(&resources.join("InfoPlist.loctable"));
    let local = folders.iter().find_map(|f| {
        let d = names.as_ref()?.get(f)?.as_dictionary()?;
        text(d, "CFBundleDisplayName").or_else(|| text(d, "CFBundleName"))
    });
    let name = local.or_else(|| text(&info, "CFBundleDisplayName")).or_else(|| text(&info, "CFBundleName"))?;
    // This page has no proper name, nor an icon.
    let name = if name == "PowerPreferences" { "Battery" } else { name };
    let extra = EXTRAS.iter().find(|e| e.0 == id);
    let setting = |title: &str, keywords: &str, anchor: Option<&str>| MacSetting {
        title: title.replace('\u{a0}', " "),
        page: name.replace('\u{a0}', " "),
        keywords: keywords.into(),
        url: match anchor {
            Some(a) => format!("x-apple.systempreferences:{id}?{}", a.replace(' ', "%20")),
            None => format!("x-apple.systempreferences:{id}"),
        },
        icon: if name == "Battery" { String::new() } else { bundle.to_string_lossy().into() },
        is_page: false,
    };
    let mut out = vec![MacSetting { is_page: true, ..setting(name, extra.map_or("", |e| e.1), None) }];
    out.extend(extra.iter().flat_map(|e| e.2).map(|(title, words)| setting(title, words, None)));

    let file = attributes
        .get("SettingsExtensionAttributes")
        .and_then(Value::as_dictionary)
        .and_then(|s| text(s, "searchTermsFileName"));
    let terms = file.and_then(|file| {
        folders.iter().find_map(|f| dictionary(&resources.join(format!("{f}.lproj/{file}.searchTerms"))))
    });
    for (anchor, group) in terms.iter().flatten() {
        let found = group.as_dictionary().and_then(|g| g.get("localizableStrings")).and_then(Value::as_array);
        for entry in found.into_iter().flatten().filter_map(Value::as_dictionary) {
            let Some(title) = text(entry, "title") else { continue };
            if !out.iter().any(|s| s.title.eq_ignore_ascii_case(title)) {
                out.push(setting(title, text(entry, "index").unwrap_or_default(), Some(anchor)));
            }
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_right_language_folder() {
        let of = |l: &str| folders(&[l.into()]);
        assert_eq!(of("en-IN"), ["en_IN", "en", "en"]);
        assert_eq!(of("pt-BR"), ["pt_BR", "pt", "en"]);
        assert_eq!(of("zh-Hans-CN"), ["zh_CN", "en"]);
        assert_eq!(of("zh-Hant-HK"), ["zh_HK", "zh_TW", "en"]);
    }

    #[test]
    fn reads_this_macs_settings() {
        let all = read(&["en-IN".into()]);
        let pages: Vec<&str> = all.iter().filter(|s| s.is_page).map(|s| s.title.as_str()).collect();
        println!("{} settings on {} pages: {pages:?}", all.len(), pages.len());
        assert!(all.len() > 300);
        for page in ["Bluetooth", "Keyboard", "Displays", "Sound", "Wallpaper", "Desktop & Dock"] {
            assert!(pages.contains(&page), "{page}");
        }
        let hidden = all.iter().find(|s| s.title == "Use smart quotes and dashes").unwrap();
        assert_eq!(hidden.page, "Keyboard");
        assert_eq!(hidden.url, "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?UseSmartQuotes");
        assert!(read(&["de-DE".into()]).iter().any(|s| s.title == "Tastatur"));
    }
}
