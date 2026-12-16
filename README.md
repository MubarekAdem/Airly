<p align="center">
  <img src="assets/branding/airly.png" width="96" alt="Airly's two white waves on blue">
</p>
<h1 align="center">Airly</h1>
<p align="center"><strong>Share files over Wi-Fi or a hotspot, even when the internet is down.</strong></p>

Airly turns a phone or computer into a temporary file server. The other device can join from the Flutter app or scan a QR code and use its browser. Files travel directly between devices without a cloud account.

## Share your first file

1. **Connect both devices** to the same private Wi-Fi network, or turn on a hotspot on one device and join it from the other.
2. **Start a host.** Open Airly, choose **Host**, select the local IP address for that network and tap **Start secure session**.
3. **Add files.** Use the picker or drop files onto the desktop app. **Folder ZIP** packages a folder into a single archive, skipping hidden entries. Leave enough temporary storage for the archive.
4. **Pair the other device.** In Airly, choose **Join** and select a nearby host or paste the HTTPS link. Compare the verification code on both screens before entering the six-digit PIN. For a browser, scan the QR code with the device camera. Read the certificate note below before entering the PIN.
5. **Approve the connection** on the host. Select individual files or enable **Auto-receive** to request current and newly shared files. Turn on **Allow uploads** to let guests send files back.
6. **End the session** when finished. The next session gets a new PIN and certificate.

## What to expect

| Feature | Behavior |
| --- | --- |
| Live file list | New shares appear while the app or browser tab stays open. |
| Transfer controls | Pause, resume or cancel active streams in the app. Interrupted connections require a new transfer. |
| Inbox | Desktop uses `Downloads/Airly` when available. Mobile uses app documents. On Android, use **Save a copy** to export a file. |
| Browser access | Downloads go to the browser's usual destination. Allow multiple downloads if prompted, or use **Save** for blocked items. |
| Appearance | The app starts with the system theme and includes a light/dark toggle. The browser follows the system theme. |

### Privacy and pairing

Airly uses HTTPS with a self-signed session certificate. The native client pins the certificate after you compare the verification code. Browsers may warn that the issuer is unknown. If you cannot verify the host, use the native client and compare codes before sharing sensitive files.

Only approve devices you recognize. Approved guests can read all shared files. Uploads have no storage quota, so enable them only for trusted guests. Keep both devices awake and the app in the foreground.

## Run from source

Install [Flutter](https://docs.flutter.dev/get-started/install) and the toolchain for your target. Run these commands from a terminal.

```sh
git clone https://github.com/MubarekAdem/Airly.git
cd Airly
flutter doctor
flutter pub get
flutter devices
flutter run -d linux
```

Replace `linux` with a device ID from `flutter devices`. The Flutter package is `airly`. The Android application ID, Apple bundle identifiers and Linux application ID are `com.mubarek.airly`.

| Target | Build command | Requirements |
| --- | --- | --- |
| Linux | `flutter build linux` | GTK 3 development libraries, Clang, CMake, Ninja and pkg-config |
| Windows | `flutter build windows` | Windows with Visual Studio and Desktop development with C++ |
| Android | `flutter build apk --debug` | Android SDK and JDK 17 |
| macOS | `flutter build macos` | macOS and Xcode |
| iOS | `flutter build ios --no-codesign` | macOS and Xcode. Select your signing team in Xcode to run on a physical device. |

The Linux debug build has been tested locally. The other target projects are included but still need device testing. Configure production signing before distribution.

### Linux desktop integration

Keep the entire bundle together. The following commands register a local release build with your desktop and add a launcher that points to the current checkout.

```sh
flutter build linux
bundle="$PWD/build/linux/x64/release/bundle"
data="${XDG_DATA_HOME:-$HOME/.local/share}"
mkdir -p "$data/applications"
install -Dm644 "$bundle/share/icons/hicolor/256x256/apps/com.mubarek.airly.png" \
  "$data/icons/hicolor/256x256/apps/com.mubarek.airly.png"
sed "s|^Exec=.*|Exec=\"$bundle/airly\"|" linux/com.mubarek.airly.desktop \
  > "$data/applications/com.mubarek.airly.desktop"
```

## Troubleshooting

- **Host missing from Nearby** — On Linux, check that Avahi is running and both `avahi-browse` and `avahi-publish-service` are installed. On Apple devices, allow local network access. Try the full session URL if multicast is unavailable.
- **Link times out** — Check that the host selected the correct network interface. Guest Wi-Fi, hotspot isolation and firewall settings can prevent devices from reaching each other.
- **Pairing fails** — Use the current PIN and approve the request within one minute. After repeated failures, wait a minute before retrying.

## Checks

```sh
dart analyze lib test
dart test/transfer_check.dart
node test/browser_check.mjs
```

The Dart check starts a temporary loopback server and exercises TLS pairing, access revocation, uploads, downloads, stream controls and folder archives. The Node.js check simulates browser auto-receive and duplicate prevention.
