"""Quality benchmark: GigaAM-v4 vs GigaAM-Multilingual-v2 on identical Russian audio.

Usage (run with the venv python, one model at a time):
  bench.py prepare                      build the clip manifest from parquet files
  bench.py run <v4|multi> <lang|-> [budget_seconds]   resumable transcription
"""
import io
import json
import random
import subprocess
import sys
import time
from pathlib import Path

WORK = Path("/tmp/gigaam-cmp")
OUT = Path(__file__).resolve().parent / "results"
PER_SET = 150
SEED = 20261224

# Spoken form for the synthesizer -> written form expected from dictation.
IT_PHRASES = [
    ("Задеплой новую версию на сервер и сделай коммит в гитхаб.", "Задеплой новую версию на сервер и сделай коммит в GitHub."),
    ("Открой докер компоуз и поменяй порт на восемь тысяч восемьдесят.", "Открой Docker Compose и поменяй порт на 8080."),
    ("Проверь логи энджинкс, там ошибка пятьсот два.", "Проверь логи nginx, там ошибка 502."),
    ("Добавь в симфони новый контроллер и роут для вебхука.", "Добавь в Symfony новый контроллер и роут для вебхука."),
    ("Нужно сделать бэкап базы май эс кью эль перед миграцией.", "Нужно сделать бэкап базы MySQL перед миграцией."),
    ("Подключи телеграм бота через апи и отправь тестовое сообщение.", "Подключи Telegram-бота через API и отправь тестовое сообщение."),
    ("Напиши промпт для клода, чтобы он сделал рефакторинг этого класса.", "Напиши промпт для Claude, чтобы он сделал рефакторинг этого класса."),
    ("Сравни джи пи ти и квен по качеству на русском языке.", "Сравни GPT и Qwen по качеству на русском языке."),
    ("Запушь ветку мейн и создай пул реквест.", "Запушь ветку main и создай pull request."),
    ("В джейсоне не хватает запятой, поэтому парсер падает.", "В JSON не хватает запятой, поэтому парсер падает."),
    ("Обнови файл ридми и поставь тег версии три точка одиннадцать.", "Обнови файл README и поставь тег версии 3.11."),
    ("Перезапусти контейнер редис и очисти кэш.", "Перезапусти контейнер Redis и очисти кэш."),
    ("Сделай кнопку синей, а отступ снизу шестнадцать пикселей.", "Сделай кнопку синей, а отступ снизу 16 пикселей."),
    ("Модель занимает полтора гигабайта оперативной памяти на макбуке.", "Модель занимает полтора гигабайта оперативной памяти на MacBook."),
    ("Поставь питон три двенадцать и создай виртуальное окружение.", "Поставь Python 3.12 и создай виртуальное окружение."),
    ("Посмотри, почему фронтенд на реакте не получает токен авторизации.", "Посмотри, почему фронтенд на React не получает токен авторизации."),
]


def prepare():
    import numpy as np
    import pyarrow.parquet as pq
    import soundfile as sf
    import torch
    import torchaudio

    wavs = WORK / "wav"
    wavs.mkdir(exist_ok=True)
    manifest = []
    for name in ["rudevices", "podlodka", "crowd", "farfield", "rulibri", "fleurs"]:
        table = pq.read_table(WORK / "data" / f"{name}.parquet")
        order = list(range(table.num_rows))
        random.Random(SEED).shuffle(order)
        taken = 0
        for i in order:
            if taken >= PER_SET:
                break
            row = table.slice(i, 1).to_pylist()[0]
            ref = (row.get("raw_transcription") or row["transcription"] or "").strip()
            audio, sr = sf.read(io.BytesIO(row["audio"]["bytes"]), dtype="float32", always_2d=True)
            audio = audio.mean(axis=1)
            dur = len(audio) / sr
            if not ref or dur < 1.0 or dur > 29.5:
                continue
            if sr != 16000:
                audio = torchaudio.functional.resample(torch.from_numpy(audio), sr, 16000).numpy()
            path = wavs / f"{name}-{i:05d}.wav"
            sf.write(path, np.clip(audio, -1, 1), 16000, subtype="PCM_16")
            manifest.append({"id": path.stem, "set": name, "wav": str(path), "ref": ref, "dur": round(dur, 2)})
            taken += 1
    for i, (spoken, written) in enumerate(IT_PHRASES):
        path = wavs / f"itsynth-{i:02d}.wav"
        aiff = path.with_suffix(".aiff")
        subprocess.run(["say", "-v", "Milena", "-o", str(aiff), spoken], check=True)
        subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-i", str(aiff), "-ar", "16000", "-ac", "1", str(path)], check=True)
        aiff.unlink()
        manifest.append({"id": path.stem, "set": "itsynth", "wav": str(path), "ref": written, "spoken": spoken,
                         "dur": round(sf.info(str(path)).duration, 2)})
    (WORK / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1))
    for name in sorted({m["set"] for m in manifest}):
        rows = [m for m in manifest if m["set"] == name]
        print(name, len(rows), "clips", round(sum(m["dur"] for m in rows)), "s")


def run(model_name, language, budget):
    import torch
    from transformers import AutoModel

    started = time.time()
    torch.set_num_threads(6)
    torch.backends.mkldnn.set_flags(False)  # oneDNN LSTM fails on this Mac: could not create a primitive
    OUT.mkdir(exist_ok=True)
    tag = model_name if language is None else f"{model_name}-{language}"
    out_path = OUT / f"{tag}.jsonl"
    done = set()
    if out_path.exists():
        done = {json.loads(line)["id"] for line in out_path.read_text().splitlines()}
    manifest = json.loads((WORK / "manifest.json").read_text())
    # Same fixed order for every model: small sets first, then the others interleaved,
    # so partial runs of different models cover the same clips.
    rank, seen = {}, {}
    for m in manifest:
        n = seen[m["set"]] = seen.get(m["set"], 0) + 1
        rank[m["id"]] = 0 if m["set"] in ("itsynth", "podlodka") else n
    manifest.sort(key=lambda m: (rank[m["id"]], m["set"], m["id"]))
    todo = [m for m in manifest if m["id"] not in done]
    if not todo:
        print("complete", len(done))
        return
    model = AutoModel.from_pretrained(str(WORK / "models" / model_name), trust_remote_code=True, device="cpu").eval()
    print("loaded in", round(time.time() - started, 1), "s", flush=True)
    audio = spent = 0.0
    count = 0
    with out_path.open("a") as out, torch.inference_mode():
        for m in todo:
            if time.time() - started > budget:
                break
            t = time.time()
            kwargs = {"language": language} if language else {}
            r = model.transcribe(m["wav"], **kwargs)
            dt = time.time() - t
            out.write(json.dumps({"id": m["id"], "raw": r["raw"].text, "e2e": r["e2e"].text, "sec": round(dt, 2)},
                                 ensure_ascii=False) + "\n")
            out.flush()
            audio += m["dur"]
            spent += dt
            count += 1
    print(f"{tag}: +{count}, total {len(done) + count}/{len(manifest)}, RTF {spent / max(audio, 1e-6):.3f}")


if __name__ == "__main__":
    if sys.argv[1] == "prepare":
        prepare()
    else:
        lang = None if sys.argv[3] == "-" else sys.argv[3]
        run(sys.argv[2], lang, float(sys.argv[4]) if len(sys.argv) > 4 else 240)
