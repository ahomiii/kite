#!/bin/bash
# Exercise the packaged app through its native picker. ffmpeg and ffprobe are
# used only by the test to generate known fixtures and independently read outputs.
set -euo pipefail
app=${1:-build/Kite.app}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/media"
ffmpeg -loglevel error -f lavfi -i testsrc2=s=320x180:r=30 -f lavfi -i sine=frequency=330 \
  -t 4 -c:v libx264 -preset ultrafast -crf 12 -c:a aac -movflags +faststart "$work/media/paced.mp4"
for height in 90 180; do
  ffmpeg -loglevel error -f lavfi -i "color=c=blue:s=$((height * 16 / 9))x$height:r=12" \
    -f lavfi -i sine=frequency=440 -t 1 -c:v libx264 -pix_fmt yuv420p -c:a aac -movflags +faststart "$work/media/$height.mp4"
  ffmpeg -loglevel error -i "$work/media/$height.mp4" -c copy -hls_time 2 -hls_list_size 0 "$work/media/$height.m3u8"
done
printf '%s\n' 'A benign production note.' > "$work/note.txt"
ffmpeg -loglevel error -i "$work/media/180.mp4" -map 0:v -map 0:a -c copy \
  -attach "$work/note.txt" -metadata:s:t:0 mimetype=text/plain -metadata title=fixture-metadata \
  -metadata:s:v:0 comment=fixture-metadata "$work/media/with-notes.mkv"
cat > "$work/media/master.m3u8" <<'HLS'
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=160x90,CODECS="avc1.42e01e,mp4a.40.2"
90.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=320x180,CODECS="avc1.42e01e,mp4a.40.2"
180.m3u8
HLS
ffmpeg -loglevel error -i "$work/media/90.mp4" -c:v libvpx -b:v 100k -c:a libopus "$work/media/web.webm"
ffmpeg -loglevel error -i "$work/media/180.mp4" -map 0:v -map 0:a -c copy -f dash "$work/media/master.mpd"
# AES-128 encrypted HLS fixture (RFC 8216 clear-key) + disguised .png TS prefix + separate audio rendition.
python3 -I - "$work/media" <<'AES'
import pathlib, subprocess, sys
media = pathlib.Path(sys.argv[1])
key_hex = "00112233445566778899aabbccddeeff"
iv_hex = "0102030405060708090a0b0c0d0e0f10"
(media / "hls.key").write_bytes(bytes.fromhex(key_hex))
# Video-only TS and Audio-only TS from 180.mp4
subprocess.check_call(["ffmpeg", "-loglevel", "error", "-i", str(media / "180.mp4"), "-map", "0:v:0", "-c", "copy", "-f", "mpegts", str(media / "v180.ts")])
subprocess.check_call(["ffmpeg", "-loglevel", "error", "-i", str(media / "180.mp4"), "-map", "0:a:0", "-c", "copy", "-f", "mpegts", str(media / "a180.ts")])
# Prepend a fake 16-byte PNG header before the TS sync bytes, then AES-128-CBC encrypt it.
fake_png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"
(media / "v180_prefixed.ts").write_bytes(fake_png + (media / "v180.ts").read_bytes())
subprocess.check_call(["openssl", "enc", "-aes-128-cbc", "-K", key_hex, "-iv", iv_hex,
                       "-in", str(media / "v180_prefixed.ts"), "-out", str(media / "v180_enc.png")])
(media / "enc_video.m3u8").write_text(
    "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n"
    f'#EXT-X-KEY:METHOD=AES-128,URI="/hls.key",IV=0x{iv_hex}\n'
    "#EXTINF:1.0,\n/v180_enc.png\n#EXT-X-ENDLIST\n"
)
(media / "enc_audio.m3u8").write_text(
    "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n"
    "#EXTINF:1.0,\n/a180.ts\n#EXT-X-ENDLIST\n"
)
(media / "enc_master.txt").write_text(
    "#EXTM3U\n"
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Main",DEFAULT=YES,URI="/enc_audio.m3u8"\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=160x90,CODECS="avc1.42e01e,mp4a.40.2"\n'
    "/90.m3u8\n"
    '#EXT-X-STREAM-INF:BANDWIDTH=450000,RESOLUTION=320x180,CODECS="avc1.42e01e",AUDIO="aud"\n'
    "/enc_video.m3u8\n"
)
AES
"$app/Contents/MacOS/Kite" -KiteBackground YES -KiteMuteAll YES -KiteDataDir "$work/profile" -restoreSession NO \
  -KitePasswordStore memory -agentAPIEnabled NO -KiteVideoTest "$work/media" -interface "${2:-brave}" -arcSidebarWidth 290 -arcSidebarHidden NO -videoDownloadsEnabled YES -showVideoDownloadButton YES
python3 -I - "$work/profile/Downloads" <<'PY'
import json, pathlib, subprocess, sys
folder = pathlib.Path(sys.argv[1])
expected = {
    'Publisher copy.mp4': [('video',90),('audio',None)],
    'Published stream.mp4': [('video',90),('audio',None)],
    'Metadata clip.mp4': [('video',90),('audio',None)],
    'Player file.mp4': [('video',180),('audio',None)],
    'Paced.mp4': [('video',180),('audio',None)],
    'Published short.mp4': [('video',180),('audio',None)],
    'Demo clip.mp4': [('video',180),('audio',None)],
    'Demo clip 2.mp4': [('video',90)],
    'Demo clip.m4a': [('audio',None)],
    'Stream.mp4': [('video',90),('audio',None)],
    'Demo clip.mp3': [('audio',None)],
    'Demo clip.wav': [('audio',None)],
    'Demo clip.flac': [('audio',None)],
    'Demo clip 2.m4a': [('audio',None)],
    'Demo clip.mov': [('video',180)],
    'Split tracks.mkv': [('video',180),('audio',None)],
    'Web clip.mp4': [('video',90),('audio',None)],
    'Page recording.mp4': [('video',90),('audio',None)],
    'Split tracks.mp4': [('video',180),('audio',None)],
    'Embedded HLS Show.mp4': [('video',180),('audio',None)],
    'XHR Dash Clip.mp4': [('video',180),('audio',None)],
}
assert set(f.name for f in folder.iterdir()) == set(expected), sorted(f.name for f in folder.iterdir())
# Direct exports in Automatic mode should preserve every compressed audio and video packet.
def stream_hashes(path):
    return subprocess.check_output(['ffmpeg', '-v', 'error', '-i', str(path), '-map', '0:v:0',
                                    '-map', '0:a:0', '-c', 'copy', '-f', 'streamhash', '-hash', 'sha256', '-'])

fixtures = folder.parent.parent / 'media'
for name, original in [('Player file.mp4', 'paced.mp4'), ('Publisher copy.mp4', '90.mp4'), ('Metadata clip.mp4', '90.mp4')]:
    assert stream_hashes(folder/name) == stream_hashes(fixtures/original), name
    print(f'{name}: audio and video packet hashes match the source')
for name, contents in expected.items():
    probe = subprocess.check_output(['ffprobe','-v','error','-show_format','-show_streams','-of','json',str(folder/name)])
    media = json.loads(probe)
    streams = media['streams']
    if name == 'Published short.mp4': assert 'fixture-metadata' not in str(media)
    ext = pathlib.Path(name).suffix[1:]
    container = {'mkv': 'matroska', 'm4a': 'm4a'}.get(ext, ext)
    assert container in media['format']['format_name'].split(','), (name, media['format']['format_name'])
    if ext in ('mp3', 'wav', 'flac', 'm4a'):
        codec = {'mp3':'mp3', 'wav':'pcm_s24le', 'flac':'flac', 'm4a':'aac'}[ext]
        assert streams[0]['codec_name'] == codec
    if name == 'Web clip.mp4': assert [s['codec_name'] for s in streams] == ['h264','aac']
    observed = [(s['codec_type'], s.get('height')) for s in streams]
    assert observed == contents, (name, observed, contents)
    print(f'{name}: {observed}')
PY
