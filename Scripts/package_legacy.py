"""Audit actual Mach-O dependencies/minimum OS, then package the iOS 15 app unsigned."""
from pathlib import Path
import hashlib, json, os, plistlib, struct, subprocess, zipfile

root = Path(__file__).resolve().parents[1]
app = root / 'build/Device/Build/Products/Release-iphoneos/CloudMusicAI.app'
info = plistlib.loads((app / 'Info.plist').read_bytes())
assert info['CFBundleIdentifier'] == os.environ['CLOUD_MUSIC_BUNDLE_ID']
assert info['CFBundleShortVersionString'] == '1.2.2' and info['CFBundleVersion'] == '7'
assert tuple(map(int, info['MinimumOSVersion'].split('.'))) <= (15, 8)
assert 'audio' in info['UIBackgroundModes']
exe = app / info['CFBundleExecutable']
data = exe.read_bytes()
assert b'DIAG-IOS15-20261123-1.2.2' in data
assert b'fixture-folder-list' not in data

def audit_macho(path):
    data = path.read_bytes()
    assert data[:4] == b'\xcf\xfa\xed\xfe', f'Expected thin 64-bit Mach-O: {path.name}'
    _, cpu, _, _, count, _, _, _ = struct.unpack_from('<8I', data)
    assert cpu == 0x100000c, 'arm64 required'
    offset, minimum, strong, weak = 32, None, [], []
    for _ in range(count):
        cmd, size = struct.unpack_from('<II', data, offset)
        assert size >= 8
        if cmd == 0x32:
            platform, value = struct.unpack_from('<II', data, offset+8)
            assert platform == 2, 'Expected iOS platform'
            minimum = (value >> 16, value >> 8 & 255, value & 255)
        elif cmd == 0x25:
            value, = struct.unpack_from('<I', data, offset+8)
            minimum = (value >> 16, value >> 8 & 255, value & 255)
        elif cmd in (0xc, 0x80000018, 0x8000001f):
            name_offset, = struct.unpack_from('<I', data, offset+8)
            name = data[offset+name_offset:offset+size].split(b'\0')[0].decode()
            (weak if cmd == 0x80000018 else strong).append(name)
        elif cmd == 0x2c:
            assert struct.unpack_from('<I', data, offset+16)[0] == 0, 'Encrypted executable'
        offset += size
    assert minimum and minimum <= (15,8,0), f'Actual binary requires {minimum}'
    assert not any('/AppIntents.framework/' in n or '/MediaIntents.framework/' in n for n in strong+weak), 'New Siri frameworks leaked into legacy build'
    assert b'_MTAudioProcessingTapCreateWithPreferredFormat\0' not in data
    assert b'_AVAudioMixInputParametersTrackMixID\0' not in data
    return {'file':str(path.relative_to(app)), 'minimum_ios':'.'.join(map(str,minimum)), 'strong_dependencies':strong, 'weak_dependencies':weak}

binaries = [audit_macho(exe)]
for path in app.rglob('*'):
    if path.is_file() and path != exe and path.read_bytes()[:4] == b'\xcf\xfa\xed\xfe':
        binaries.append(audit_macho(path))
assert not (app/'embedded.mobileprovision').exists()
assert not list(app.rglob('_CodeSignature'))
output = root/'build/CloudMusicAI-unsigned.ipa'
with zipfile.ZipFile(output,'w',zipfile.ZIP_DEFLATED) as z:
    for file in app.rglob('*'):
        if file.is_file(): z.write(file,'Payload/CloudMusicAI.app/'+file.relative_to(app).as_posix())
with zipfile.ZipFile(output) as z: assert z.testzip() is None
report = dict(display_name=info['CFBundleDisplayName'],bundle_id=info['CFBundleIdentifier'],version=info['CFBundleShortVersionString'],build=info['CFBundleVersion'],minimum_ios=info['MinimumOSVersion'],program_build='DIAG-IOS15-20261123-1.2.2',sha256=hashlib.sha256(output.read_bytes()).hexdigest(),size=output.stat().st_size,signing='unsigned; user signs',binaries=binaries,siri_ai='not included; iOS 15 compatibility build',radio_equalizer='whole-mix processing unavailable on iOS 15; songs use per-track tap',device_validation='not performed',xcode=subprocess.check_output(['xcodebuild','-version'],text=True).strip())
(root/'build/package-audit.json').write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
print(json.dumps(report,ensure_ascii=False,indent=2))
