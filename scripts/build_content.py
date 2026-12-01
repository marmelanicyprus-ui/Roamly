#!/usr/bin/env python3
"""Сборка статей сайта roamly.rest (запускается в GitHub Actions перед публикацией).

site/content/<lang>/<slug>.md  →  site/<lang>/<slug>/index.html
  шапка файла (YAML): title, description, date (ГГГГ-ММ-ДД), необязательно faq: [{q, a}, …]
  одинаковый <slug> на разных языках = переводы одной статьи (hreflang связывает их).

Обновляет site/sitemap.xml (статичные страницы + статьи) и раздел «Guides» в site/llms.txt
(между маркерами; остальной текст llms.txt не трогает). j.html, .well-known/, CNAME и файлы
подтверждения не трогает. Стили берутся из site/index.html — статьи выглядят как сайт.
"""
import glob
import html
import json
import os
import re
from datetime import datetime, timezone

import markdown
import yaml

SITE = "site"
CONTENT = os.path.join(SITE, "content")
BASE = "https://roamly.rest"
LANGS = ["ru", "en", "de", "es", "pt"]
APK = "https://github.com/marmelanicyprus-ui/Roamly/releases/download/android/roamly.apk"
MARK_A, MARK_B = "<!-- guides:start -->", "<!-- guides:end -->"

CTA = {
    "ru": ("Roamly Rest — поездка вместе, даже без интернета", "Чат, карта группы, общие траты, план и инструменты гида. Телефоны рядом обмениваются данными по Bluetooth и Wi‑Fi. Без регистрации.", "Скачать для Android", "Подробнее о приложении", "Вопросы и ответы"),
    "en": ("Roamly Rest — travel together, even offline", "Group chat, map, shared expenses, trip plan and tools for guides. Nearby phones sync over Bluetooth and Wi‑Fi. No sign-up.", "Download for Android", "About the app", "FAQ"),
    "de": ("Roamly Rest — gemeinsam reisen, auch ohne Internet", "Gruppenchat, Karte, gemeinsame Ausgaben, Reiseplan und Werkzeuge für Guides. Telefone in der Nähe synchronisieren über Bluetooth und WLAN. Ohne Registrierung.", "Für Android laden", "Mehr über die App", "Fragen und Antworten"),
    "es": ("Roamly Rest — viajar juntos, incluso sin internet", "Chat del grupo, mapa, gastos compartidos, plan del viaje y herramientas para guías. Los teléfonos cercanos se sincronizan por Bluetooth y Wi‑Fi. Sin registro.", "Descargar para Android", "Sobre la app", "Preguntas frecuentes"),
    "pt": ("Roamly Rest — viajar juntos, mesmo sem internet", "Chat do grupo, mapa, despesas compartilhadas, plano da viagem e ferramentas para guias. Telefones próximos sincronizam por Bluetooth e Wi‑Fi. Sem cadastro.", "Baixar para Android", "Sobre o app", "Perguntas frequentes"),
}

ARTICLE_CSS = """
  .article{max-width:760px;margin:0 auto;padding:32px 0 48px}
  .article h1{font-size:clamp(28px,5vw,40px);line-height:1.15;margin:0 0 8px}
  .article .meta{color:var(--mut);font-size:14px;margin:0 0 24px}
  .article h2{margin:32px 0 8px} .article p,.article li{font-size:17px;line-height:1.65}
  .article table{border-collapse:collapse;width:100%;margin:16px 0}
  .article th,.article td{border:1px solid rgba(127,127,127,.3);padding:8px;text-align:left}
  .article img{max-width:100%;height:auto;border-radius:12px}
  .cta-box{margin:40px 0 0;padding:24px;border-radius:20px;background:var(--acc-soft,rgba(15,118,110,.08))}
  .cta-box h2{margin:0 0 8px} .cta-box .btns{display:flex;gap:12px;flex-wrap:wrap;margin-top:16px}
  .cta-box .btn{display:inline-block;padding:12px 20px;border-radius:12px;font-weight:600;text-decoration:none;border:1px solid var(--line);color:var(--fg)}
  .cta-box .btn-primary{background:var(--acc);color:var(--on-acc);border-color:var(--acc)}
  .faq details{margin:8px 0;padding:12px 16px;border-radius:12px;background:rgba(127,127,127,.08)}
  .faq summary{cursor:pointer;font-weight:600}
"""


def site_style():
    """Общие стили из site/index.html — статьи выглядят как главная."""
    s = open(os.path.join(SITE, "index.html"), encoding="utf-8").read()
    m = re.search(r"<style>(.*?)</style>", s, re.S)
    return m.group(1) if m else ""


BRAND_SVG = """<svg viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true"><rect width="64" height="64" rx="16" fill="var(--acc)"/><path d="M33 12L33 41L16 41Z" fill="#FFFFFF"/><path d="M36 18L48 41L36 41Z" fill="#99F6E4"/><path d="M13 44H51L46 51C45 52.3 43.5 53 42 53H22C20.5 53 19 52.3 18 51L13 44Z" fill="#FFFFFF"/></svg>"""


def parse(path):
    raw = open(path, encoding="utf-8").read()
    m = re.match(r"^---\s*\n(.*?)\n---\s*\n(.*)$", raw, re.S)
    if not m:
        raise ValueError(f"нет YAML-шапки: {path}")
    meta = yaml.safe_load(m.group(1)) or {}
    for k in ("title", "description"):
        if not meta.get(k):
            raise ValueError(f"нет поля {k}: {path}")
    body = markdown.markdown(m.group(2), extensions=["tables", "fenced_code"])
    return meta, body


def page(p, style, alternates):
    lang, e = p["lang"], html.escape
    cta = CTA.get(lang, CTA["en"])
    schema = [{
        "@context": "https://schema.org",
        "@type": "Article",
        "headline": p["title"],
        "description": p["description"],
        "inLanguage": lang,
        "datePublished": p["date"],
        "dateModified": p["updated"],
        "author": {"@type": "Organization", "name": "Roamly Rest", "url": BASE},
        "publisher": {"@type": "Organization", "name": "Roamly Rest", "url": BASE},
        "mainEntityOfPage": p["url"],
    }]
    faq_html = ""
    if p["faq"]:
        schema.append({
            "@context": "https://schema.org",
            "@type": "FAQPage",
            "mainEntity": [{"@type": "Question", "name": q["q"], "acceptedAnswer": {"@type": "Answer", "text": q["a"]}} for q in p["faq"]],
        })
        faq_html = f'<section class="faq"><h2>{e(cta[4])}</h2>' + "".join(
            f"<details><summary>{e(q['q'])}</summary><p>{e(q['a'])}</p></details>" for q in p["faq"]) + "</section>"
    hreflang = "".join(f'\n  <link rel="alternate" hreflang="{l}" href="{u}">' for l, u in sorted(alternates.items()))
    if "en" in alternates:
        hreflang += f'\n  <link rel="alternate" hreflang="x-default" href="{alternates["en"]}">'
    ld = json.dumps(schema, ensure_ascii=False, indent=2).replace("</", "<\\/")
    return f"""<!doctype html>
<html lang="{lang}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>{e(p['title'])} — Roamly Rest</title>
  <meta name="description" content="{e(p['description'])}">
  <link rel="canonical" href="{p['url']}">{hreflang}
  <meta property="og:type" content="article">
  <meta property="og:url" content="{p['url']}">
  <meta property="og:title" content="{e(p['title'])}">
  <meta property="og:description" content="{e(p['description'])}">
  <meta property="og:image" content="{BASE}/og.png">
  <meta name="twitter:card" content="summary_large_image">
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <script type="application/ld+json">
{ld}
  </script>
  <style>{style}{ARTICLE_CSS}</style>
</head>
<body>
<header>
  <div class="container nav">
    <a class="brand" href="/">{BRAND_SVG}<span>Roamly Rest</span></a>
  </div>
</header>
<main class="container">
  <article class="article">
    <h1>{e(p['title'])}</h1>
    <p class="meta">{e(p['date'])}</p>
    {p['body']}
    {faq_html}
    <section class="cta-box">
      <h2>{e(cta[0])}</h2>
      <p>{e(cta[1])}</p>
      <div class="btns"><a class="btn btn-primary" href="{APK}">{e(cta[2])}</a><a class="btn" href="/">{e(cta[3])}</a></div>
    </section>
  </article>
</main>
<footer>
  <div class="container foot-inner">
    <div><strong>Roamly Rest</strong></div>
    <div class="foot-links"><a href="/">roamly.rest</a><a href="/privacy.html">Privacy</a></div>
  </div>
</footer>
</body>
</html>
"""


def build():
    today = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    pages = []
    for path in sorted(glob.glob(os.path.join(CONTENT, "*", "*.md"))):
        lang = os.path.basename(os.path.dirname(path))
        slug = os.path.splitext(os.path.basename(path))[0]
        if lang not in LANGS or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", slug):
            print(f"пропуск {path}: язык {lang} или имя файла (только a-z, 0-9, -)")
            continue
        meta, body = parse(path)
        date = str(meta.get("date") or today)
        pages.append({
            "lang": lang,
            "slug": slug,
            "title": str(meta["title"]),
            "description": str(meta["description"]),
            "date": date,
            "updated": str(meta.get("updated") or date),
            "faq": [q for q in (meta.get("faq") or []) if isinstance(q, dict) and q.get("q") and q.get("a")],
            "body": body,
            "url": f"{BASE}/{lang}/{slug}/",
        })
    by_slug = {}
    for p in pages:
        by_slug.setdefault(p["slug"], {})[p["lang"]] = p["url"]
    style = site_style()
    for p in pages:
        out = os.path.join(SITE, p["lang"], p["slug"])
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, "index.html"), "w", encoding="utf-8") as f:
            f.write(page(p, style, by_slug[p["slug"]]))
    sitemap(pages, today)
    llms(pages)
    print(f"статей: {len(pages)}")


def sitemap(pages, today):
    urls = [
        f"  <url><loc>{BASE}/</loc><lastmod>{today}</lastmod><changefreq>weekly</changefreq><priority>1.0</priority></url>",
        f"  <url><loc>{BASE}/privacy.html</loc><changefreq>monthly</changefreq><priority>0.5</priority></url>",
        f"  <url><loc>{BASE}/llms.txt</loc><changefreq>weekly</changefreq><priority>0.3</priority></url>",
    ]
    for p in sorted(pages, key=lambda x: x["url"]):
        urls.append(f"  <url><loc>{p['url']}</loc><lastmod>{p['updated']}</lastmod><priority>0.8</priority></url>")
    with open(os.path.join(SITE, "sitemap.xml"), "w", encoding="utf-8") as f:
        f.write('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n' + "\n".join(urls) + "\n</urlset>\n")


def llms(pages):
    """Раздел «Guides» в llms.txt между маркерами; основной текст файла остаётся как есть."""
    path = os.path.join(SITE, "llms.txt")
    s = open(path, encoding="utf-8").read()
    if MARK_A in s:
        s = s[: s.index(MARK_A)].rstrip() + "\n"
    if not pages:
        open(path, "w", encoding="utf-8").write(s)
        return
    lines = ["", MARK_A, "## Guides and use cases"]
    for p in sorted(pages, key=lambda x: (x["lang"], x["slug"])):
        lines.append(f"- [{p['title']}]({p['url']}) ({p['lang']}): {p['description']}")
    lines.append(MARK_B)
    with open(path, "w", encoding="utf-8") as f:
        f.write(s.rstrip() + "\n" + "\n".join(lines) + "\n")


if __name__ == "__main__":
    build()
