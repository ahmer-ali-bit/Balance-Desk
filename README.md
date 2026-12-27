# Ledger Pro

A cross-platform ledger and account-management app built with **Flutter** —
for tracking customer balances, daily snapshots and inventory entries, with
PDF/CSV exports.

Ledger Pro runs on **Android, iOS, Windows, macOS, Linux and Web** from a
single Flutter codebase.

## Features

- **Customer balances** — keep a clear, up-to-date record of who owes what
- **Daily snapshots** — a day-by-day view of account activity
- **Inventory entries** — record stock alongside your accounts
- **Linked workspaces** — organise accounts across more than one workspace
- **PDF / CSV export** — generate and share reports and statements
- **QR codes** — generate and scan QR codes in-app
- **Biometric lock** — protect the app with device authentication
- **Local-first storage** — data stored on-device with SQLite, with
  Supabase integration for cloud-backed features

## Tech Stack

- **Flutter** / **Dart** (Flutter ≥ 3.44, Dart SDK ^3.12)
- **Provider** for state management
- **SQLite** (`sqflite`) for local storage
- **Supabase** (`supabase_flutter`) for backend services
- **PDF generation & printing** (`pdf`, `printing`)
- **QR generation & scanning** (`qr_flutter`, `mobile_scanner`)
- **Biometric authentication** (`local_auth`) and secure storage
  (`flutter_secure_storage`)

## Screenshots

<!-- TODO: add screenshots here, e.g. docs/screenshots/home.png -->

_Screenshots coming soon._

## Getting Started

### Prerequisites

- [Flutter SDK](https://docs.flutter.dev/get-started/install) (≥ 3.44)
- The toolchain for your target platform (Android Studio / Xcode /
  Visual Studio, as applicable)

### Run the app

```bash
git clone https://github.com/ahmer-ali-bit/Balance-Desk.git
cd Balance-Desk
flutter pub get
flutter run
```

### Build a release

```bash
flutter build apk --release      # Android
flutter build windows --release  # Windows
flutter build macos --release    # macOS
```

## Author

**Ahmer Ali** — Mobile App Developer (Flutter)
GitHub: [@ahmer-ali-bit](https://github.com/ahmer-ali-bit)
