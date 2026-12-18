"""Prepares the web version (Chrome / Edge / Safari on Windows or Mac) for Firebase Hosting.

Run once, after `flutter create --platforms=web .` and `flutterfire configure`:
    python3 tools/setup_web.py

It:
  * adds the "hosting" settings to firebase.json (keeps everything already there)
  * writes .firebaserc with your Firebase project
  * names the browser tab / installed web app "Beauty Souqa Trading"
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP_NAME = "Beauty Souqa Trading"


def project_id() -> str:
    opts = ROOT / "lib" / "firebase_options.dart"
    if not opts.exists():
        sys.exit("lib/firebase_options.dart not found - run `flutterfire configure` first.")
    m = re.search(r"projectId:\s*'([^']+)'", opts.read_text())
    if not m:
        sys.exit("Could not find the Firebase project id in lib/firebase_options.dart.")
    if "static const FirebaseOptions web" not in opts.read_text():
        print("WARNING: no web settings in firebase_options.dart yet.")
        print("         Run:  flutterfire configure --platforms=android,ios,web")
    return m.group(1)


def main() -> int:
    pid = project_id()

    fj = ROOT / "firebase.json"
    data = json.loads(fj.read_text()) if fj.exists() else {}
    data["hosting"] = {
        "public": "build/web",
        "ignore": ["firebase.json", "**/.*", "**/node_modules/**"],
        "rewrites": [{"source": "**", "destination": "/index.html"}],
        "headers": [
            {"source": "/index.html", "headers": [{"key": "Cache-Control", "value": "no-cache"}]},
            {"source": "/flutter_service_worker.js", "headers": [{"key": "Cache-Control", "value": "no-cache"}]},
        ],
    }
    fj.write_text(json.dumps(data, indent=2) + "\n")
    (ROOT / ".firebaserc").write_text(json.dumps({"projects": {"default": pid}}, indent=2) + "\n")

    web = ROOT / "web"
    if not web.exists():
        print("NOTE: no web folder yet - run:  flutter create --platforms=web .")
    else:
        index = web / "index.html"
        if index.exists():
            html = index.read_text()
            html = re.sub(r"<title>.*?</title>", f"<title>{APP_NAME}</title>", html, flags=re.S)
            html = re.sub(r'(<meta name="apple-mobile-web-app-title" content=")[^"]*', rf"\g<1>{APP_NAME}", html)
            index.write_text(html)
        manifest = web / "manifest.json"
        if manifest.exists():
            m = json.loads(manifest.read_text())
            m["name"] = APP_NAME
            m["short_name"] = APP_NAME
            m["description"] = f"{APP_NAME} – stock and point of sale"
            m["theme_color"] = "#D62360"
            m["background_color"] = "#FFFFFF"
            manifest.write_text(json.dumps(m, indent=2) + "\n")

    print(f"Ready. Firebase project: {pid}")
    print("Next:  flutter build web --release")
    print("Then:  firebase deploy --only hosting")
    print(f"Your link will be:  https://{pid}.web.app")
    return 0


if __name__ == "__main__":
    sys.exit(main())
