import html
import math
import os
import re
import shutil
import subprocess
import threading
import time
import uuid
from pathlib import Path

import requests
from flask import Flask, redirect, render_template_string, request, send_from_directory, url_for

app = Flask(__name__)

BASE_DIR = Path(__file__).resolve().parent
WORK_DIR = BASE_DIR / "work"
CLIPS_DIR = BASE_DIR / "clips"
WORK_DIR.mkdir(parents=True, exist_ok=True)
CLIPS_DIR.mkdir(parents=True, exist_ok=True)

COOKIES_FILE = BASE_DIR / "cookies.txt"
GROQ_API_KEY = os.getenv("GROQ_API_KEY", "").strip()
MAX_UPLOAD_MB = 2048
ALLOWED_EXTENSIONS = {".mp4", ".mov", ".mkv", ".webm", ".avi", ".m4v"}

JOBS = {}
JOBS_LOCK = threading.Lock()
MAX_STORED_JOBS = 30

HTML = """<!doctype html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>ClipPro Auto — Shorts & TikTok</title>
<style>
  body { font-family: system-ui, -apple-system, sans-serif; background:#0b0d12; color:#f3f5f8; margin:0; padding:20px; }
  .box { max-width:600px; margin:0 auto; }
  h1 { margin:0 0 6px; font-size:28px; }
  p.sub { color:#9aa3b2; margin:0 0 18px; font-size:14px; line-height:1.45; }
  .card { background:#141821; border:1px solid #232a38; border-radius:14px; padding:16px; margin-bottom:16px; }
  label { display:block; font-size:13px; color:#b8c1d1; margin:12px 0 6px; }
  input, select { width:100%; box-sizing:border-box; background:#0d1017; color:#fff; border:1px solid #2a3242; border-radius:10px; padding:12px; font-size:15px; }
  button { width:100%; margin-top:16px; background:#2563eb; color:#fff; border:0; border-radius:12px; padding:14px; font-size:16px; font-weight:600; cursor:pointer; }
  button:hover { background:#1d4ed8; }
  .btn-sec { display:inline-block; background:#1b2230; color:#93c5fd; text-decoration:none; padding:10px 14px; border-radius:10px; font-size:14px; margin-bottom:14px; }
  .clip { background:#141821; border:1px solid #232a38; border-radius:14px; padding:14px; margin-bottom:14px; }
  .err { color:#fca5a5; white-space:pre-wrap; font-size:13px; background:#241216; border:1px solid #5c1d28; padding:10px; border-radius:10px; margin-top:8px; }
  .ok { color:#4ade80; font-weight:600; }
  video { width:100%; max-height:460px; border-radius:10px; margin-top:10px; background:#000; }
  .meta { color:#9aa3b2; font-size:13px; margin-top:4px; }
  a.dl { display:inline-block; margin-top:10px; color:#60a5fa; text-decoration:none; font-weight:600; }
</style>
</head>
<body>
<div class="box">
  <h1>ClipPro Auto</h1>
  <p class="sub">Repère les passages les plus dynamiques d'une vidéo longue (MrBeast, streamers, podcasts) et génère des clips verticaux 9:16 pour YouTube Shorts et TikTok.</p>

  <form class="card" method="post" action="/create" enctype="multipart/form-data">
    <label>Lien YouTube</label>
    <input name="url" type="url" placeholder="https://www.youtube.com/watch?v=...">

    <label>Ou importer un fichier vidéo local (MP4, MOV, MKV, WEBM)</label>
    <input type="file" name="file" accept="video/*">

    <label>Nombre de clips à extraire</label>
    <select name="num_clips">
      <option value="2">2 clips</option>
      <option value="3" selected>3 clips</option>
      <option value="5">5 clips</option>
    </select>

    <label>Durée max par clip</label>
    <select name="duration">
      <option value="20">20 s</option>
      <option value="30" selected>30 s</option>
      <option value="45">45 s</option>
      <option value="60">60 s</option>
    </select>

    <label>Accroche (optionnel, générée automatiquement si vide)</label>
    <input name="hook" maxlength="60" placeholder="Ex : LE RETOURNEMENT DE SITUATION">

    <button type="submit">Générer les clips viraux</button>
  </form>

  <a class="btn-sec" href="/">Actualiser l'état des clips</a>

  {% if has_active_job %}
  <script>
    setTimeout(function () {
      if (!document.hidden) {
        window.location.reload();
      }
    }, 4000);
  </script>
  {% endif %}

  {% for job in jobs %}
  <div class="clip">
    <div><strong>{{ job.title }}</strong></div>
    <div class="meta">Statut : {{ job.status }}</div>
    {% if job.error %}
      <div class="err">{{ job.error }}</div>
    {% endif %}
    {% for c in job.outputs %}
      <div style="margin-top:12px; padding-top:10px; border-top:1px solid #232a38;">
        <div class="ok">Clip {{ loop.index }} — {{ c.hook }} ({{ c.start }}s → {{ c.end }}s)</div>
        <video controls playsinline preload="metadata" src="/clips/{{ c.filename }}"></video>
        <a class="dl" href="/clips/{{ c.filename }}" download>Télécharger le clip {{ loop.index }}</a>
      </div>
    {% endfor %}
  </div>
  {% endfor %}
</div>
</body>
</html>"""


def check_binary(name):
    if shutil.which(name) is None:
        raise RuntimeError(f"Outil requis introuvable sur le système : '{name}'. Installez-le avant de lancer l'application.")


def run_cmd(cmd, timeout=600):
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"La commande a dépassé le délai autorisé ({timeout}s) : {' '.join(cmd[:2])}") from exc
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()
        tail = "\n".join(detail.splitlines()[-12:]) if detail else f"Code retour {res.returncode}"
        raise RuntimeError(tail)
    return res.stdout


def is_valid_youtube_url(url):
    return bool(re.match(r"^https?://(www\.)?(youtube\.com|youtu\.be)/.+", url.strip(), re.IGNORECASE))


def download_source(url, upload_path, job_dir):
    check_binary("ffmpeg")
    check_binary("ffprobe")

    if upload_path and upload_path.exists():
        ext = upload_path.suffix.lower()
        if ext not in ALLOWED_EXTENSIONS:
            ext = ".mp4"
        dst = job_dir / f"source{ext}"
        shutil.move(str(upload_path), str(dst))
        shutil.rmtree(upload_path.parent, ignore_errors=True)
        return dst, upload_path.name

    if not url or not is_valid_youtube_url(url):
        raise RuntimeError("Veuillez fournir un lien YouTube valide ou importer un fichier vidéo local.")

    check_binary("yt-dlp")
    out_tmpl = str(job_dir / "source.%(ext)s")
    cmd = [
        "yt-dlp",
        "--no-playlist",
        "--no-warnings",
        "-f", "bv*[height<=1080][ext=mp4]+ba[ext=m4a]/bv*[height<=1080]+ba/b[height<=1080]/best",
        "--merge-output-format", "mp4",
        "-o", out_tmpl,
    ]
    if COOKIES_FILE.exists() and COOKIES_FILE.stat().st_size > 0:
        cmd += ["--cookies", str(COOKIES_FILE)]
    cmd.append(url)
    run_cmd(cmd, timeout=900)

    matches = [p for p in job_dir.glob("source.*") if p.is_file() and p.suffix.lower() != ".part"]
    if not matches:
        raise RuntimeError("Téléchargement terminé mais aucun fichier vidéo exploitable n'a été trouvé.")
    return matches[0], url


def get_video_duration(video_path):
    out = run_cmd([
        "ffprobe",
        "-v", "error",
        "-show_entries", "format=duration",
        "-of", "default=noprint_wrappers=1:nokey=1",
        str(video_path),
    ])
    try:
        dur = float(out.strip())
    except ValueError as exc:
        raise RuntimeError("Impossible de lire la durée de la vidéo.") from exc
    if not math.isfinite(dur) or dur <= 0:
        raise RuntimeError("La durée détectée pour la vidéo est invalide.")
    return max(5.0, dur)


def fallback_moments(duration, num_clips, clip_len):
    effective_len = min(float(clip_len), duration)
    if duration <= effective_len:
        return [{"start": 0.0, "end": round(duration, 1), "hook": "MOMENT CLÉ #1"}]

    max_start = max(0.0, duration - effective_len)
    step = max_start / max(num_clips - 1, 1) if num_clips > 1 else 0.0
    moments = []
    for i in range(num_clips):
        start = round(min(max_start, i * step), 1)
        end = round(min(duration, start + effective_len), 1)
        moments.append({"start": start, "end": end, "hook": f"MOMENT FORT #{i + 1}"})
    return moments


def detect_loud_moments(video_path, duration, num_clips, clip_len):
    """Détecte les moments les plus dynamiques via l'analyse du niveau sonore."""
    effective_len = min(float(clip_len), duration)
    if duration <= effective_len + 2.0:
        return fallback_moments(duration, num_clips, effective_len)

    raw_txt = run_cmd([
        "ffmpeg",
        "-hide_banner",
        "-i", str(video_path),
        "-vn",
        "-af", "asegments=1,astats=metadata=1:reset=1,ametadata=print:key=lavfi.astats.Overall.RMS_level:file=-",
        "-f", "null", "-",
    ], timeout=600)

    samples = []
    cur_t = None
    for line in raw_txt.splitlines():
        m_t = re.search(r"pts_time:(\d+(?:\.\d+)?)", line)
        if m_t:
            cur_t = float(m_t.group(1))
        m_db = re.search(r"RMS_level=(-?\d+(?:\.\d+)?|-inf|inf)", line)
        if m_db and cur_t is not None:
            raw_db = m_db.group(1)
            if raw_db not in ("-inf", "inf"):
                db = float(raw_db)
                if math.isfinite(db) and db > -70.0:
                    samples.append((cur_t, db))
            cur_t = None

    if not samples:
        return fallback_moments(duration, num_clips, effective_len)

    # Agrégation par tranches de 2 secondes pour lisser les pics ponctuels
    buckets = {}
    for t, db in samples:
        b = int(t // 2) * 2
        if b not in buckets or db > buckets[b]:
            buckets[b] = db

    ranked_times = sorted(buckets.items(), key=lambda item: item[1], reverse=True)
    max_start = max(0.0, duration - effective_len)
    min_gap = max(effective_len * 0.85, 8.0)

    chosen = []
    for peak_t, _ in ranked_times:
        start = max(0.0, min(peak_t - effective_len * 0.25, max_start))
        if all(abs(start - prev_start) >= min_gap for prev_start, _ in chosen):
            end = min(duration, start + effective_len)
            chosen.append((round(start, 1), round(end, 1)))
        if len(chosen) >= num_clips:
            break

    if not chosen:
        return fallback_moments(duration, num_clips, effective_len)

    chosen.sort(key=lambda pair: pair[0])
    return [
        {"start": s, "end": e, "hook": f"MOMENT FORT #{idx + 1}"}
        for idx, (s, e) in enumerate(chosen)
    ]


def detect_moments_with_groq(video_path, duration, num_clips, clip_len, job_dir):
    """Utilise Groq Whisper + Llama si GROQ_API_KEY est configurée."""
    audio_path = job_dir / "audio.mp3"
    run_cmd([
        "ffmpeg", "-y", "-hide_banner",
        "-i", str(video_path),
        "-vn", "-ac", "1", "-ar", "16000", "-b:a", "48k",
        str(audio_path),
    ], timeout=600)

    with open(audio_path, "rb") as f:
        tr_resp = requests.post(
            "https://api.groq.com/openai/v1/audio/transcriptions",
            headers={"Authorization": f"Bearer {GROQ_API_KEY}"},
            files={"file": ("audio.mp3", f, "audio/mpeg")},
            data={"model": "whisper-large-v3-turbo", "response_format": "json"},
            timeout=180,
        )
    tr_resp.raise_for_status()
    transcript_text = (tr_resp.json().get("text") or "").strip()[:12000]
    if not transcript_text:
        return detect_loud_moments(video_path, duration, num_clips, clip_len)

    prompt = (
        f"Durée totale de la vidéo : {int(duration)} secondes.\n"
        f"Extrais au maximum {num_clips} moments très accrocheurs (chacun de {int(clip_len)}s max) "
        f"pour YouTube Shorts / TikTok à partir de cette transcription.\n"
        f"Réponds UNIQUEMENT avec des lignes au format : debut_secondes|fin_secondes|accroche_courte\n\n"
        f"Transcription :\n{transcript_text}"
    )
    chat_resp = requests.post(
        "https://api.groq.com/openai/v1/chat/completions",
        headers={
            "Authorization": f"Bearer {GROQ_API_KEY}",
            "Content-Type": "application/json",
        },
        json={
            "model": "llama-3.3-70b-versatile",
            "temperature": 0.4,
            "messages": [{"role": "user", "content": prompt}],
        },
        timeout=90,
    )
    chat_resp.raise_for_status()
    content = chat_resp.json()["choices"][0]["message"]["content"]

    effective_len = min(float(clip_len), duration)
    moments = []
    for line in content.splitlines():
        parts = [p.strip() for p in line.split("|")]
        if len(parts) >= 2:
            try:
                raw_s = float(re.sub(r"[^\d.]", "", parts[0]) or "0")
                raw_e = float(re.sub(r"[^\d.]", "", parts[1]) or str(raw_s + effective_len))
                s = max(0.0, min(raw_s, max(0.0, duration - 3.0)))
                e = max(s + 3.0, min(raw_e, s + effective_len, duration))
                raw_hook = parts[2] if len(parts) >= 3 and parts[2] else f"CLIP VIRAL #{len(moments) + 1}"
                hook = re.sub(r"\s+", " ", raw_hook).strip()[:45] or f"CLIP VIRAL #{len(moments) + 1}"
                moments.append({"start": round(s, 1), "end": round(e, 1), "hook": hook})
            except ValueError:
                continue
        if len(moments) >= num_clips:
            break

    return moments if moments else detect_loud_moments(video_path, duration, num_clips, clip_len)


def sanitize_hook_text(text):
    cleaned = html.unescape(text or "")
    cleaned = re.sub(r"[\r\n\t]+", " ", cleaned)
    # Garde les lettres, chiffres, espaces et ponctuation simple pour éviter les erreurs de police ffmpeg
    cleaned = re.sub(r"[^\w\s.,!?'-]", "", cleaned, flags=re.UNICODE)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    return (cleaned[:50] or "MOMENT FORT")


def escape_drawtext(text):
    safe = sanitize_hook_text(text)
    safe = safe.replace("\\", "\\\\")
    safe = safe.replace(":", "\\:")
    safe = safe.replace("'", "\\'")
    safe = safe.replace("%", "\\%")
    return safe


def render_vertical_clip(src_video, start_s, end_s, hook_text, out_path):
    dur = max(2.0, end_s - start_s)
    display_hook = sanitize_hook_text(hook_text)
    escaped_hook = escape_drawtext(display_hook)

    vf_with_text = (
        "scale=1080:1920:force_original_aspect_ratio=decrease,"
        "pad=1080:1920:(ow-iw)/2:(oh-ih)/2:black,"
        f"drawtext=text='{escaped_hook}':fontcolor=white:fontsize=44:box=1:boxcolor=black@0.72:boxborderw=14:x=(w-text_w)/2:y=160"
    )
    vf_fallback = (
        "scale=1080:1920:force_original_aspect_ratio=decrease,"
        "pad=1080:1920:(ow-iw)/2:(oh-ih)/2:black"
    )

    base_cmd = [
        "ffmpeg", "-y", "-hide_banner",
        "-ss", str(start_s),
        "-t", str(dur),
        "-i", str(src_video),
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "24",
        "-c:a", "aac", "-b:a", "128k",
        "-movflags", "+faststart",
        str(out_path),
    ]

    try:
        cmd_text = base_cmd[:-6] + ["-vf", vf_with_text] + base_cmd[-6:]
        run_cmd(cmd_text, timeout=600)
        return display_hook
    except RuntimeError:
        # Repli sans drawtext si le binaire ffmpeg n'est pas compilé avec libfreetype
        cmd_plain = base_cmd[:-6] + ["-vf", vf_fallback] + base_cmd[-6:]
        run_cmd(cmd_plain, timeout=600)
        return display_hook


def prune_old_jobs():
    with JOBS_LOCK:
        if len(JOBS) > MAX_STORED_JOBS:
            for old_id in list(JOBS.keys())[:-MAX_STORED_JOBS]:
                JOBS.pop(old_id, None)


def process_job(job_id, url, upload_path, num_clips, clip_len, custom_hook):
    job_dir = WORK_DIR / job_id
    job_dir.mkdir(parents=True, exist_ok=True)

    def set_status(msg, err=None, active=None):
        with JOBS_LOCK:
            if job_id in JOBS:
                JOBS[job_id]["status"] = msg
                if active is not None:
                    JOBS[job_id]["active"] = active
                if err is not None:
                    JOBS[job_id]["error"] = err

    try:
        set_status("Téléchargement / préparation de la vidéo…", active=True)
        src_video, title = download_source(url, upload_path, job_dir)
        with JOBS_LOCK:
            if job_id in JOBS:
                JOBS[job_id]["title"] = title

        set_status("Analyse des moments les plus intéressants…", active=True)
        duration = get_video_duration(src_video)

        if GROQ_API_KEY:
            try:
                moments = detect_moments_with_groq(src_video, duration, num_clips, clip_len, job_dir)
            except Exception:
                moments = detect_loud_moments(src_video, duration, num_clips, clip_len)
        else:
            moments = detect_loud_moments(src_video, duration, num_clips, clip_len)

        outputs = []
        total = len(moments)
        for idx, m in enumerate(moments, start=1):
            set_status(f"Montage vertical 9:16 du clip {idx}/{total}…", active=True)
            out_name = f"{job_id}_clip{idx}.mp4"
            out_path = CLIPS_DIR / out_name
            raw_hook = custom_hook if custom_hook else m["hook"]
            final_hook = render_vertical_clip(src_video, m["start"], m["end"], raw_hook, out_path)
            outputs.append({
                "filename": out_name,
                "start": m["start"],
                "end": m["end"],
                "hook": final_hook,
            })

        with JOBS_LOCK:
            if job_id in JOBS:
                JOBS[job_id]["outputs"] = outputs
                JOBS[job_id]["status"] = f"Terminé ({len(outputs)} clips prêts)"
                JOBS[job_id]["active"] = False
    except Exception as e:
        set_status("Échec", err=str(e), active=False)
    finally:
        shutil.rmtree(job_dir, ignore_errors=True)
        if upload_path and upload_path.parent.exists():
            shutil.rmtree(upload_path.parent, ignore_errors=True)


def parse_bounded_int(raw_val, default_val, min_val, max_val):
    try:
        val = int(raw_val)
    except (TypeError, ValueError):
        return default_val
    return max(min_val, min(val, max_val))


@app.route("/", methods=["GET"])
def index():
    with JOBS_LOCK:
        jobs_list = list(reversed(list(JOBS.values())))
        has_active = any(j.get("active") for j in jobs_list)
    return render_template_string(HTML, jobs=jobs_list, has_active_job=has_active)


@app.route("/create", methods=["POST"])
def create():
    url = (request.form.get("url") or "").strip()
    num_clips = parse_bounded_int(request.form.get("num_clips"), 3, 1, 6)
    clip_len = parse_bounded_int(request.form.get("duration"), 30, 10, 90)
    custom_hook = (request.form.get("hook") or "").strip()

    upload_path = None
    f = request.files.get("file")
    job_id = uuid.uuid4().hex[:10]

    if f and f.filename:
        f.seek(0, os.SEEK_END)
        size_mb = f.tell() / (1024 * 1024)
        f.seek(0)
        if size_mb > MAX_UPLOAD_MB:
            prune_old_jobs()
            with JOBS_LOCK:
                JOBS[job_id] = {
                    "title": Path(f.filename).name,
                    "status": "Échec",
                    "error": f"Fichier trop volumineux ({int(size_mb)} Mo max autorisé : {MAX_UPLOAD_MB} Mo).",
                    "outputs": [],
                    "active": False,
                }
            return redirect(url_for("index"))

        tmp_dir = WORK_DIR / f"upload_{job_id}"
        tmp_dir.mkdir(parents=True, exist_ok=True)
        safe_name = Path(f.filename).name
        upload_path = tmp_dir / safe_name
        f.save(str(upload_path))

    if not url and not upload_path:
        return redirect(url_for("index"))

    prune_old_jobs()
    with JOBS_LOCK:
        JOBS[job_id] = {
            "title": url or upload_path.name,
            "status": "En attente…",
            "error": None,
            "outputs": [],
            "active": True,
        }

    threading.Thread(
        target=process_job,
        args=(job_id, url, upload_path, num_clips, clip_len, custom_hook),
        daemon=True,
    ).start()
    return redirect(url_for("index"))


@app.route("/clips/<path:filename>")
def clips(filename):
    return send_from_directory(CLIPS_DIR, filename, as_attachment=False)


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8000, threaded=True)
