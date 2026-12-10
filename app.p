import array, os, subprocess, threading, uuid
from pathlib import Path
import requests
from flask import Flask, request, redirect, send_from_directory, render_template_string

app = Flask(__name__)
OUT = Path("clips").resolve(); OUT.mkdir(exist_ok=True)
KEY = os.getenv("GROQ_API_KEY")  # facultatif : sous-titres
COOKIES_FILE = Path("cookies.txt")

def run(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True).stdout

def secs(t):
    s = 0
    for p in t.split(":"):
        s = s * 60 + float(p.replace(",", "."))
    return s

def best_start(src, dur):
    """Début du passage le plus sonore."""
    a = array.array("h", run("ffmpeg", "-i", src, "-vn", "-ac", "1", "-ar", "8000", "-f", "s16le", "-"))
    loud = [sum(map(abs, a[i:i + 8000])) for i in range(0, len(a), 8000)]
    return max(range(max(1, len(loud) - dur + 1)), key=lambda i: sum(loud[i:i + dur]))

def line(a, b, style, text):
    stamp = lambda t: f"0:{int(t // 60):02}:{t % 60:05.2f}"
    text = text.replace("{", "").replace("}", "").replace("\\", "").replace("\n", " ")
    return f"Dialogue: 0,{stamp(a)},{stamp(b)},{style},{text}"

def captions(d, src, start, dur, hook):
    rows = ["[Script Info]", "ScriptType: v4.00+", "PlayResX: 720", "PlayResY: 1280", "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, OutlineColour, BackColour, Bold, BorderStyle, Outline, Alignment, MarginL, MarginR, MarginV",
        "Style: Hook,DejaVu Sans,50,&H00000000,&H00FFFFFF,&H00FFFFFF,-1,3,12,8,50,50,140",
        "Style: Sub,DejaVu Sans,62,&H0000FFFF,&H00000000,&H00000000,-1,1,5,2,40,40,300",
        "[Events]", "Format: Layer, Start, End, Style, Text"]
    if hook:
        rows.append(line(0, dur, "Hook", hook))
    if KEY:
        try:
            audio = d / "audio.mp3"
            run("ffmpeg", "-y", "-ss", str(start), "-t", str(dur), "-i", src, "-vn", "-ac", "1", "-ar", "16000", str(audio))
            r = requests.post("https://api.groq.com/openai/v1/audio/transcriptions",
                headers={"Authorization": f"Bearer {KEY}"},
                files={"file": ("a.mp3", audio.read_bytes())},
                data={"model": "whisper-large-v3-turbo", "response_format": "verbose_json",
                      "timestamp_granularities[]": "word"}, timeout=120)
            r.raise_for_status()
            w = r.json()["words"]
            for i in range(0, len(w), 3):
                g = w[i:i + 3]
                rows.append(line(g[0]["start"], g[-1]["end"], "Sub", " ".join(x["word"].strip() for x in g).upper()))
        except Exception as e:
            print("Sous-titres ignorés :", e)
    (d / "subs.ass").write_text("\n".join(rows), encoding="utf-8")

def download_youtube(url, d):
    base_cmd = [
        "yt-dlp",
        "--no-playlist",
        "--extractor-args", "youtube:player_client=android,web",
        "-S", "res:1080",
        "--merge-output-format", "mp4",
        "-o", str(d / "source.%(ext)s"),
    ]
    if COOKIES_FILE.exists():
        base_cmd.extend(["--cookies", str(COOKIES_FILE)])
    base_cmd.extend(["--", url])
    try:
        run(*base_cmd)
    except subprocess.CalledProcessError:
        try:
            run("python3", "-m", "pip", "install", "-U", "yt-dlp")
        except Exception:
            pass
        run(*base_cmd)

def work(d, url, start, dur, hook):
    status = d / "status.txt"
    try:
        if url:
            status.write_text("Téléchargement…")
            download_youtube(url, d)
        src = str(next(d.glob("source*")))
        status.write_text("Montage…")
        a = secs(start) if start else best_start(src, dur)
        captions(d, src, a, dur, hook)
        vf = ("split[a][b];"
              "[a]scale=270:480:force_original_aspect_ratio=increase,crop=270:480,boxblur=10,scale=1080:1920[bg];"
              "[b]scale=1080:1920:force_original_aspect_ratio=decrease:force_divisible_by=2[fg];"
              f"[bg][fg]overlay=(W-w)/2:(H-h)/2,setsar=1,ass={d}/subs.ass")
        run("ffmpeg", "-y", "-ss", str(a), "-t", str(dur), "-i", src, "-vf", vf,
            "-af", "loudnorm=I=-14:TP=-1.5", "-ar", "48000", "-c:v", "libx264", "-preset", "veryfast",
            "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", str(d / "clip.mp4"))
        Path(src).unlink()
        status.write_text("OK")
    except Exception as e:
        err = getattr(e, "stderr", None)
        status.write_text("Erreur : " + (err.decode(errors="ignore")[-400:] if err else str(e)))

PAGE = """<!doctype html><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{background:#000;color:#fff;font-family:system-ui;padding:20px}
input,select,button{width:100%;box-sizing:border-box;padding:14px;margin:6px 0;border:0;border-radius:12px;background:#222;color:#fff;font-size:16px}
button{background:#0a84ff}video{width:100%}a{color:#0a84ff}</style>
<h1>ClipPro</h1>
<form method="post" enctype="multipart/form-data">
<input name="url" type="url" placeholder="Colle le lien YouTube">
<p>ou un fichier :</p><input name="file" type="file" accept="video/*">
<input name="start" placeholder="Début, ex 1:25 (vide = auto)">
<select name="dur"><option value="20">20 s</option><option value="30" selected>30 s</option><option value="45">45 s</option></select>
<input name="hook" maxlength="40" placeholder="Accroche">
<button>Créer le clip</button></form>
<p><a href="/">🔄 Actualiser mes clips</a></p>
{% for id, s in clips %}
  {% if s == "OK" %}<video controls playsinline preload="metadata" src="/clips/{{id}}"></video>
  <a href="/clips/{{id}}?dl=1">Télécharger</a>
  {% else %}<p>{{s}}</p>{% endif %}
{% endfor %}"""

@app.route("/", methods=["GET", "POST"])
def home():
    if request.method == "POST":
        url = request.form["url"].strip()
        f = request.files.get("file")
        if url.startswith("https://") or (f and f.filename):
            d = OUT / uuid.uuid4().hex[:8]; d.mkdir()
            if not url:
                f.save(d / "source.upload")
            (d / "status.txt").write_text("En attente…")
            threading.Thread(target=work, args=(d, url, request.form["start"].strip(),
                             int(request.form["dur"]), request.form["hook"][:40])).start()
        return redirect("/")
    dirs = sorted(OUT.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True)
    return render_template_string(PAGE, clips=[(p.name, (p / "status.txt").read_text())
                                  for p in dirs if (p / "status.txt").exists()])

@app.route("/clips/<id>")
def get_clip(id):
    return send_from_directory(OUT, f"{id}/clip.mp4", as_attachment="dl" in request.args)

app.run(host="0.0.0.0", port=8000)
