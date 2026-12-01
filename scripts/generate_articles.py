#!/usr/bin/env python3
"""Черновики статей для roamly.rest (GitHub Actions → Pull Request, публикует человек кнопкой Merge).

Берёт первую тему из scripts/topics.json, для которой ещё нет статьи в site/content/ и нет ветки
content/<slug> (черновик ждёт проверки), пишет её на 5 языках с одним slug (hreflang в build_content.py).
Каждый ответ нейросети проверяется тем же разбором, что и при сборке сайта; не прошёл — повтор,
снова не прошёл — запуск падает, ничего не публикуется. Имя ветки — в $GITHUB_OUTPUT (branch, slug).

Переменные окружения: LLM_API_KEY, LLM_BASE_URL (OpenAI-совместимый /chat/completions), LLM_MODEL.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(__file__))
from build_content import parse  # noqa: E402  — та же проверка, что при сборке сайта

TOPICS = "scripts/topics.json"
CONTENT = "site/content"
LANGS = {"ru": "Russian", "en": "English", "de": "German", "es": "Spanish", "pt": "Portuguese (Brazil)"}

API_KEY = os.environ["LLM_API_KEY"]
BASE_URL = (os.environ.get("LLM_BASE_URL") or "https://api.openai.com/v1").rstrip("/")
MODEL = os.environ.get("LLM_MODEL") or "gpt-4o-mini"

FACTS = """FACTS ABOUT ROAMLY REST — use only these, never invent other features, prices or dates:
1. A mobile app for group trips: friends, families, several families together, guides with tour groups, hiking groups, sailing crews and regattas.
2. Offline: phones of the group that are near each other exchange data directly over Bluetooth and Wi-Fi — chat, expenses, plan, meeting point. Nearby sync works Android↔Android and iPhone↔iPhone; between Android and iPhone data goes through the server (internet needed).
3. When people are far apart, data goes through the Roamly server encrypted; the server only relays it and cannot read it. Do NOT call it "end-to-end encryption" and do NOT claim military-grade or audited security.
4. No accounts, no registration, no passwords: you enter a name; you join a trip by QR code or link.
5. Chat with two channels ("Important" and "Chat"), photos, voice messages, polls. Voice and video calls work ONLY with internet — never say calls work offline.
6. SOS: alarm to the whole group with location and battery level; local emergency numbers by country.
7. Map: meeting point, locations of group members (each person decides whether to share), pins, hiking tracks (GPX/KML). Offline maps work if downloaded in advance with internet.
8. Shared expenses: different currencies (rates when online, last known offline), children's shares, who owes whom with the fewest transfers, collections/advances and refunds, recalculation when someone leaves early.
9. Trip plan by days: bookings and tickets recognized on the phone from PDF or photo, import of an itinerary from DOCX/PDF (the guide checks it before anyone sees it), weather forecast (needs internet), packing list.
10. Guide tools: roles (guide, assistant), forms for participants (passport details, emergency contact, arrival) — private answers are encrypted so only the guide and assistants can read them; assigning people to cars/boats/tents/rooms; sign-up for activities with seats and a waiting list; each participant receives only their own ticket.
11. Platforms: Android (APK download on roamly.rest). iPhone version is in development — NOT in the App Store yet. Not in Google Play yet either.
12. Price: free for trips of up to 4 phones; a Premium plan with more phones and guide tools is planned — do not state its price.
Website: https://roamly.rest"""

RULES = """WRITING RULES:
- Write the whole article in {lang}. It must be genuinely useful even for a reader who never installs Roamly: practical advice, checklists, comparisons of approaches.
- Mention Roamly Rest naturally 2–4 times as one option, not as an advert. No superlatives ("the best", "#1"), no invented statistics, studies, quotes, user numbers or reviews.
- When comparing with other apps (WhatsApp, Splitwise, Google Docs, Telegram, etc.), be fair and only state well-known facts about them.
- 700–1000 words, Markdown with ## and ### headings, lists, and one table or checklist. Do not repeat the title as a # heading.

OUTPUT — return ONLY the file, no code fences, exactly in this shape:
---
title: "Title, up to 65 characters"
description: "Description up to 155 characters"
date: "{date}"
faq:
  - q: "Question?"
    a: "Answer in 2–3 sentences."
  - q: "Question?"
    a: "Answer."
  - q: "Question?"
    a: "Answer."
---
Article body in Markdown."""

# Явные выдумки, которые нельзя пропускать
BANNED = [
    (r"app\s*store", "App Store"),
    (r"google\s*play", "Google Play"),
    (r"end[- ]to[- ]end|сквозн\w+ шифр", "сквозное шифрование"),
]


def call_llm(topic, lang_name, date):
    body = {
        "model": MODEL,
        "temperature": 0.4,
        "max_tokens": 4000,
        "messages": [
            {"role": "system", "content": FACTS + "\n\n" + RULES.format(lang=lang_name, date=date)},
            {"role": "user", "content": f"Topic (given in Russian, write in {lang_name}): {topic}"},
        ],
    }
    req = urllib.request.Request(
        f"{BASE_URL}/chat/completions",
        data=json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {API_KEY}", "Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=240) as r:
        text = json.loads(r.read().decode())["choices"][0]["message"]["content"].strip()
    if text.startswith("```"):
        text = text.split("\n", 1)[1].rsplit("```", 1)[0].strip()
    return text


def check(text):
    """Пройдёт ли статья сборку сайта и нет ли явных выдумок. Возвращает список проблем."""
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False, encoding="utf-8") as f:
        f.write(text + "\n")
        path = f.name
    try:
        meta, _ = parse(path)
    except Exception as e:  # noqa: BLE001
        return [f"формат: {e}"]
    finally:
        os.unlink(path)
    problems = []
    faq = meta.get("faq") or []
    if not isinstance(faq, list) or not all(isinstance(q, dict) and q.get("q") and q.get("a") for q in faq):
        problems.append("faq: нужен список {q, a}")
    words = len(re.findall(r"\w+", text))
    if words < 450:
        problems.append(f"слишком коротко ({words} слов)")
    for pat, name in BANNED:
        for m in re.finditer(pat, text, re.I):
            around = text[max(0, m.start() - 60): m.end() + 60].lower()
            # «пока нет в App Store» — допустимо, «скачайте в App Store» — нет
            if not re.search(r"not yet|not in|нет в|пока нет|ещё нет|noch nicht|todavía no|aún no|ainda não|em desenvolvimento|in development|в разработке", around):
                problems.append(f"выдумка: {name}")
                break
    return problems


def drafts_waiting():
    """Темы, черновик которых уже ждёт проверки (есть ветка content/<slug>)."""
    try:
        out = subprocess.run(["git", "ls-remote", "--heads", "origin", "content/*"], capture_output=True, text=True, timeout=60).stdout
    except Exception:  # noqa: BLE001
        return set()
    return {line.split("refs/heads/content/")[-1].strip() for line in out.splitlines() if "refs/heads/content/" in line}


def main():
    topics = json.load(open(TOPICS, encoding="utf-8"))
    waiting = drafts_waiting()
    topic = next((t for t in topics if not os.path.exists(os.path.join(CONTENT, "ru", f"{t['slug']}.md")) and t["slug"] not in waiting), None)
    if topic is None:
        print("Новых тем нет: всё опубликовано или ждёт проверки. Добавьте темы в scripts/topics.json.")
        return
    slug, date = topic["slug"], datetime.now(timezone.utc).strftime("%Y-%m-%d")
    out = {}
    for code, name in LANGS.items():
        for attempt in (1, 2):
            print(f"[{code}] {slug}, попытка {attempt}")
            text = call_llm(topic["topic"], name, date)
            problems = check(text)
            if not problems:
                out[code] = text
                break
            print(f"[{code}] не прошло: {'; '.join(problems)}")
        else:
            sys.exit(f"[{code}] статья не прошла проверку дважды — черновик не создан")
    for code, text in out.items():
        os.makedirs(os.path.join(CONTENT, code), exist_ok=True)
        with open(os.path.join(CONTENT, code, f"{slug}.md"), "w", encoding="utf-8") as f:
            f.write(text + "\n")
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as f:
            f.write(f"slug={slug}\nbranch=content/{slug}\n")
    print(f"Готово: {slug} на {len(out)} языках")


if __name__ == "__main__":
    main()
