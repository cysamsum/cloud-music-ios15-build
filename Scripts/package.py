"""Package the compiled app for local SignTools signing and verify Siri metadata."""
from pathlib import Path
import hashlib
import json
import os
import plistlib
import re
import subprocess
import zipfile

root = Path(__file__).resolve().parents[1]
app = root / 'build/Device/Build/Products/Release-iphoneos/CloudMusicAI.app'
info = plistlib.loads((app / 'Info.plist').read_bytes())
expected_id = os.environ.get('CLOUD_MUSIC_BUNDLE_ID', 'app.cloudmusic.siri')
assert re.fullmatch(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', expected_id), 'Invalid bundle identifier'
assert info['CFBundleIdentifier'] == expected_id
assert info['CFBundleDisplayName'] == '云音乐 AI'
assert info['CFBundleShortVersionString'] == '1.2.14' and info['CFBundleVersion'] == '19'
executable = (app / info['CFBundleExecutable']).read_bytes()
assert b'DIAG-20261222-WORDTIMING-1.2.14' in executable, 'Missing diagnostic build marker'
assert 'audio' in info['UIBackgroundModes']
metadata = [p for p in app.rglob('*') if p.is_file() and '.appintents' in str(p)]
assert metadata, 'Missing compiler-generated App Intents metadata'
contents = b'\n'.join(p.read_bytes() for p in metadata)
actions = json.loads((app / 'Metadata.appintents/extract.actionsdata').read_bytes())['actions']
assert actions['PlayPodcastIntent']['isDiscoverable'] is True
assert actions['PlayPodcastIntent']['openAppWhenRun'] is False
for value in [b'PlayAudioIntent', b'SongEntity', b'ArtistEntity', b'PlayArtistIntent', b'SearchMusicIntent', b'RadioEntity', b'PlayRadioIntent', b'ResumeMusicIntent', b'PauseMusicIntent', b'NextMusicIntent', b'PreviousMusicIntent']:
    assert value in contents, f'Missing Siri definition: {value!r}'
for value in [b'PodcastShowEntity', b'PodcastEpisodeEntity', b'PlayPodcastIntent']:
    assert value in contents, f'Missing podcast Siri definition: {value!r}'
assert (app / 'Lyrics/music-text.js').is_file()
assert (app / 'opencc-TSCharacters.txt').is_file()
assert not (app / 'embedded.mobileprovision').exists(), 'Cloud compilation must not use a private signing profile'
output = root / 'build/CloudMusicAI-unsigned.ipa'
with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_DEFLATED) as z:
    for file in app.rglob('*'):
        if file.is_file(): z.write(file, 'Payload/CloudMusicAI.app/' + file.relative_to(app).as_posix())
with zipfile.ZipFile(output) as z: assert z.testzip() is None
version = subprocess.check_output(['xcodebuild', '-version'], text=True).strip()
sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-version'], text=True).strip()
report = {'display_name': info['CFBundleDisplayName'], 'bundle_id': info['CFBundleIdentifier'],
          'version': info['CFBundleShortVersionString'], 'build': info['CFBundleVersion'],
          'program_build': 'DIAG-20261222-WORDTIMING-1.2.14',
          'executable_sha256': hashlib.sha256(executable).hexdigest(),
          'minimum_ios': info['MinimumOSVersion'], 'xcode': version, 'sdk': sdk,
          'sha256': hashlib.sha256(output.read_bytes()).hexdigest(), 'size': output.stat().st_size,
          'app_intents_metadata': [p.relative_to(app).as_posix() for p in metadata],
          'podcast_action_discoverable': actions['PlayPodcastIntent']['isDiscoverable'],
          'siri_ai_preview_tools_compiled': tuple(int(x) for x in sdk.split('.')[:2]) >= (27, 3),
          'signing': 'unsigned; sign with local SignTools Development profile',
          'app_intents_integration_tests': 'not run; require app and UI-test runner signed with same development team',
          'siri_evaluations': 'not run; require SDK 27.3, Apple Intelligence and a development-signed device build',
          'device_validation': 'not performed'}
(root / 'build/package-audit.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
print(json.dumps(report, ensure_ascii=False, indent=2))
