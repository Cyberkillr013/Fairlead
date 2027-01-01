#!/usr/bin/env python3
"""Checks the website in docs/ after build-site.py: links, titles, structured data, sitemap, claims.

Usage: Scripts/check-site.py
"""
import html, json, pathlib, re, sys, xml.etree.ElementTree as ET
from html.parser import HTMLParser

SITE = "https://fairlead.wristvault.net/"
DOCS = pathlib.Path(__file__).resolve().parent.parent / "docs"
problems = []
VOID = {"meta", "link", "img", "br", "input", "rect", "circle", "path", "stop", "base"}

class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.tags, self.ids, self.links, self.faq, self.open, self.text, self.ld = [], [], [], [], [], [], []
        self.question, self.in_q = None, 0

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        self.tags.append((tag, a))
        if "id" in a: self.ids.append(a["id"])
        self.links += [a[k] for k in ("href", "src") if k in a]
        if tag not in VOID: self.open.append((tag, a))
        if tag == "img" and "alt" not in a: self.tags.append(("noalt", a))
        if tag == "h3" and any(x.get("class") == "q" for _, x in self.open): self.faq.append([a.get("id"), "", ""])

    def handle_endtag(self, tag):
        if tag in VOID: return
        if not self.open or self.open[-1][0] != tag: self.tags.append(("unbalanced", {"tag": tag})); return
        self.open.pop()

    def handle_data(self, data):
        names = [t for t, _ in self.open]
        if "script" in names:
            if self.open[-1][1].get("type") == "application/ld+json": self.ld.append(data)
            return
        self.text.append(data)
        if self.faq and any(x.get("class") == "q" for _, x in self.open): self.faq[-1][1 if "h3" in names else 2] += data

same = lambda t: " ".join(t.split())
pages = {}
for f in sorted(DOCS.glob("*.html")):
    if f.name.startswith("google"): continue
    pages[f.name] = p = Page()
    p.raw = f.read_text()
    p.feed(p.raw)
    p.close()

titles, descs, software = {}, {}, []
for name, p in pages.items():
    say = lambda text: problems.append(f"{name}: {text}")
    count = lambda tag, **kw: [a for t, a in p.tags if t == tag and all(a.get(k) == v for k, v in kw.items())]
    for bad in count("unbalanced"): say(f"unbalanced </{bad['tag']}>")
    for bad in count("noalt"): say("picture without alt")
    if len(count("h1")) != 1: say("needs exactly one h1")
    if len(count("title")) != 1: say("needs exactly one title")
    if len(p.ids) != len(set(p.ids)): say("the same id twice")
    for link in p.links:
        if re.match(r"(https?:|mailto:|data:)", link) and not link.startswith(SITE): continue
        path, _, part = link.replace(SITE, "").partition("#")
        target = name if not path and link.startswith("#") else "index.html" if path in ("", "./", "/") else path
        if target not in pages and not (DOCS / target).is_file(): say(f"broken link {link}")
        elif part and part not in pages[target].ids: say(f"no such place {link}")
    if name == "404.html": continue
    url = SITE + ("" if name == "index.html" else name)
    title = html.unescape(re.search(r"<title>(.*?)</title>", p.raw).group(1))
    desc = [a["content"] for a in count("meta", name="description")]
    if len(desc) != 1: say("needs exactly one description")
    if not 40 <= len(title) <= 66: say(f"title has {len(title)} characters")
    if not 100 <= len(desc[0]) <= 165: say(f"description has {len(desc[0])} characters")
    if title in titles or desc[0] in descs: say("title or description used twice")
    titles[title], descs[desc[0]] = name, name
    if [a["href"] for a in count("link", rel="canonical")] != [url]: say("canonical")
    if [a["content"] for a in count("meta", property="og:url")] != [url]: say("og:url")
    if "max-snippet:-1" not in count("meta", name="robots")[0]["content"]: say("robots")
    if len(p.ld) != 1: say("needs exactly one JSON-LD block")
    graph = json.loads(p.ld[0])["@graph"]
    ids = [n["@id"] for n in graph]
    if len(ids) != len(set(ids)): say("the same @id twice")
    for n in graph:
        if n["@type"] == "SoftwareApplication": software.append((name, n))
    if "aggregateRating" in p.ld[0] or '"review"' in p.ld[0]: say("ratings don't belong here")
    page = next(n for n in graph if "Page" in str(n["@type"]))
    data = [(q["url"].split("#")[1], same(q["name"]), same(q["acceptedAnswer"]["text"])) for q in page.get("mainEntity", [])]
    seen = [(i, same(q), same(a)) for i, q, a in p.faq]
    if data != seen: say("FAQ data and visible questions differ")
    for step in (s for n in graph if n["@type"] == "HowTo" for s in n["step"]):
        if same(step["name"] + ". " + step["text"]) not in same("".join(p.text)): say(f"step not on the page: {step['name']}")
    text = same("".join(p.text))
    for wrong in ("Lorem", "TODO", "TBD", "signed and notarized", "100% open source"):
        if wrong in text: say(f"says {wrong!r}")
    if re.search(r"Fairlead is (a |an )?(free,? )?(and )?open[- ]source", text): say("calls Fairlead open source")

main = next(n for name, n in software if name == "index.html")
for name, n in software:
    if any(main.get(k) != v for k, v in n.items()): problems.append(f"{name}: describes the app differently from the homepage")
listed = [e.text for e in ET.parse(DOCS / "sitemap.xml").iter("{http://www.sitemaps.org/schemas/sitemap/0.9}loc")]
real = [SITE + ("" if n == "index.html" else n) for n in pages if n != "404.html"]
if sorted(listed) != sorted(real): problems.append(f"sitemap differs: {set(listed) ^ set(real)}")
near = {l.partition('#')[0] for l in pages["index.html"].links}
for n in pages:
    if n not in near | {"404.html", "index.html"}: problems.append(f"{n}: not linked from the homepage")
for text in ("llms.txt", "llms-full.txt"):
    for link in re.findall(re.escape(SITE) + r"[\w./#-]*", (DOCS / text).read_text()):
        path, _, part = link.replace(SITE, "").partition("#")
        path = path.rstrip(".") or "index.html"
        if not (DOCS / path).is_file() or part and part not in pages[path].ids: problems.append(f"{text}: broken link {link}")

print("\n".join(problems) or f"{len(pages)} pages, {sum(len(p.faq) for p in pages.values())} questions: nothing wrong")
sys.exit(bool(problems))
