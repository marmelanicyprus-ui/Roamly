# Статьи сайта

Файл `site/content/<язык>/<slug>.md` → страница `https://roamly.rest/<язык>/<slug>/`.
Языки: ru, en, de, es, pt. Имя файла — латиница, цифры, дефис. Один и тот же slug на разных
языках — переводы одной статьи (связываются через hreflang).

```markdown
---
title: "Заголовок"
description: "1–2 предложения для поиска и ИИ"
date: 2026-12-01
faq:            # не обязательно — блок «Вопросы и ответы» + разметка FAQPage
  - q: "Вопрос?"
    a: "Ответ."
---
Текст статьи в Markdown.
```

Сборка и публикация — сами при push в main (`.github/workflows/pages.yml`, `scripts/build_content.py`).
