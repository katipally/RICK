---
app: System Settings
bundle: com.apple.systempreferences
words: settings, preferences, wifi, bluetooth, privacy, permission, permissions
---
Routes, in order: the system tool for volume, brightness, dark mode, Do Not Disturb (it beats opening Settings), then the apps tool openURL with an x-apple.systempreferences: URL to land on the pane, then the driver tools to read and set controls there. Scripting System Settings is not worth it.
Pane URLs (x-apple.systempreferences:<id>), ids read from this Mac's settings extensions:
- Wi-Fi com.apple.wifi-settings-extension
- Bluetooth com.apple.BluetoothSettings
- Network com.apple.Network-Settings.extension
- Sound com.apple.Sound-Settings.extension
- Displays com.apple.Displays-Settings.extension
- Appearance com.apple.Appearance-Settings.extension
- Battery com.apple.Battery-Settings.extension
- Keyboard com.apple.Keyboard-Settings.extension
- Notifications com.apple.Notifications-Settings.extension
- Software Update com.apple.Software-Update-Settings.extension
- Storage com.apple.settings.Storage
- General com.apple.systempreferences.GeneralSettings
- Login Items com.apple.LoginItems-Settings.extension
- Date and Time com.apple.Date-Time-Settings.extension
Privacy panes: x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility, then Privacy_ScreenCapture, Privacy_Automation, Privacy_Camera, Privacy_Microphone, Privacy_Calendars, Privacy_Photos.
Goals:
- Open a pane: apps openURL with the URL. done_when value of the window title holding the pane name.
- Toggle a switch: read the pane with get_window_state, click the switch by its label. done_when value with the label and the new state, or element for the label.
- Check a setting: get_window_state and read the control; do not change it.
- Grant a permission: open the Privacy pane, tell the user to switch the app on; do not click it for them.
Pitfalls:
- The pane loads after the window appears; read again if the control is missing.
- Settings is sensitive: password, Touch ID and admin prompts are the user's to answer.
- An id that fails to open means the pane moved; open Settings and use its search field instead.
