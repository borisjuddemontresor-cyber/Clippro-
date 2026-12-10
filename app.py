import os, shutil, subprocess, uuid
from pathlib import Path
from urllib.parse import urlparse
from fastapi import FastAPI, Form, File, UploadFile, HTTPException, BackgroundTasks
from fastapi.responses import FileResponse

app = FastAPI()
JOBS = Path("jobs"); JOBS.mkdir(exist_ok=True)
CODE = os.environ["CLIP_CODE"]
SITES = ("youtube.com", "youtu.be", "tiktok.com", "twitch.tv", "instagram.com")
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"

def run(cmd):
    subprocess.run(cmd, check=True, capture_output=True, timeout=900)

def make_clip(d, url, start, end, text):
    try:
        if url:
            run(["yt-dlp", "--no-playlist", "--max-filesize", "500M", "-S", "res:1080",
                 "--merge-output-format", "mp4", "-o", str(d / "source.%(ext)s"), "--", url])
        src = next(d.glob("source*"))
        vf = "scale=trunc(iw/2)*2:trunc(ih/2)*2"
        if text:
            (d / "text.txt").write_text(text, encoding="utf-8")
            vf += (",drawbox=y=ih*0.08:w=iw:h=ih*0.065:color=black@0.6:t=fill"
                   f",drawtext=textfile={d}/text.txt:expansion=none:fontfile={FONT}"
                   ":fontsize=h/32:fontcolor=white:x=(w-tw)/2:y=h*0.112-th/2")
        run(["ffmpeg", "-y", "-ss", str(start), "-i", str(src), "-t", str(end - start),
             "-vf", vf, "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p",
             "-c:a", "aac", "-movflags", "+faststart", str(d / "tmp.mp4")])
        (d / "tmp.mp4").rename(d / "clip.mp4")
    except Exception as e:
        msg = getattr(e, "stderr", None)
        (d / "error.txt").write_text(msg.decode(errors="ignore")[-300:] if msg else str(e))

@app.get("/")
def home():
    return FileResponse("index.html")

@app.post("/clip")
def clip(tasks: BackgroundTasks, code: str = Form(), start: float = Form(), end: float = Form(),
         url: str = Form(""), text: str = Form(""), file: UploadFile | None = File(None)):
    if code != CODE:
        raise HTTPException(403, "Mauvais code")
    if not 0 <= start < end or end - start > 180:
        raise HTTPException(400, "Le clip doit durer entre 0 et 180 s")
    if url:
        u = urlparse(url)
        host = u.hostname or ""
        if u.scheme != "https" or not any(host == s or host.endswith("." + s) for s in SITES):
            raise HTTPException(400, "Lien non accepté")
    elif not file or not file.filename:
        raise HTTPException(400, "Ajoute un lien ou un fichier")
    job = uuid.uuid4().hex
    d = JOBS / job; d.mkdir()
    if not url:
        with open(d / "source.upload", "wb") as out:
            shutil.copyfileobj(file.file, out)
    tasks.add_task(make_clip, d, url, start, end, text[:80])
    return {"job": job}

@app.get("/status/{job}")
def status(job: str):
    if not job.isalnum() or not (JOBS / job).is_dir():
        raise HTTPException(404, "Clip introuvable")
    d = JOBS / job
    if (d / "clip.mp4").exists():
        return {"state": "ok"}
    if (d / "error.txt").exists():
        return {"state": "error", "detail": (d / "error.txt").read_text()}
    return {"state": "wait"}

@app.get("/download/{job}")
def download(job: str):
    if not job.isalnum() or not (JOBS / job / "clip.mp4").exists():
        raise HTTPException(404)
    return FileResponse(JOBS / job / "clip.mp4", filename="clip.mp4")
