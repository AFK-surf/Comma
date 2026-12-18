#!/usr/bin/env python3
"""Validate App Store product page metadata before it is proposed or pushed.

Input (one path argument):
  * a JSON file with one locale's fields, or a map of locale -> fields
    ({"en-US": {...}} or {"locales": {"en-US": {...}}});
  * an `asc metadata` directory: app-info/<locale>.json and
    version/<version>/<locale>.json (the newest version unless --version);
  * a Fastlane directory: <locale>/name.txt, subtitle.txt, keywords.txt,
    promotional_text.txt, description.txt, release_notes.txt.

Output: one JSON object on stdout. Exit code 0 without errors, 1 with
errors, 2 when the input cannot be read. Python 3 standard library only.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import unicodedata
from pathlib import Path

LIMITS = {
    "name": 30,
    "subtitle": 30,
    "keywords": 100,
    "promotional_text": 170,
    "description": 4000,
    "whats_new": 4000,
}

FIELD_ALIASES = {
    "name": "name",
    "app_name": "name",
    "title": "name",
    "subtitle": "subtitle",
    "keywords": "keywords",
    "promotional_text": "promotional_text",
    "promotionaltext": "promotional_text",
    "promotext": "promotional_text",
    "description": "description",
    "whats_new": "whats_new",
    "whatsnew": "whats_new",
    "release_notes": "whats_new",
    "releasenotes": "whats_new",
}

FASTLANE_FILES = {
    "name.txt": "name",
    "subtitle.txt": "subtitle",
    "keywords.txt": "keywords",
    "promotional_text.txt": "promotional_text",
    "description.txt": "description",
    "release_notes.txt": "whats_new",
}

# Words the App Store already matches or that waste keyword characters.
STOPWORDS = {
    "app", "apps", "free", "iphone", "ipad", "ios", "apple", "best", "new",
    "the", "a", "an", "and", "or", "for", "of", "with", "application",
}

# Claims and price terms that App Review guideline 2.3.7 asks to keep out
# of the name and subtitle, and that need proof elsewhere.
CLAIM_PATTERNS = [
    ("best", re.compile(r"\bbest\b", re.I)),
    ("#1", re.compile(r"(?:#\s?1\b|\bno\.?\s?1\b|\bnumber\s+one\b)", re.I)),
    ("free", re.compile(r"\bfree\b", re.I)),
    ("top", re.compile(r"\btop\b", re.I)),
    ("cheapest", re.compile(r"\bcheapest\b", re.I)),
    ("最好", re.compile(r"最好|第一|免费|最佳")),
]

# Localizations that the App Store indexes for keywords in a storefront.
# Source: Apple's "Localizations indexed per storefront" table.
STOREFRONT_LOCALES = {
    "US": ["en-US", "es-MX", "zh-Hans", "zh-Hant", "ko", "vi", "ru", "fr-FR", "pt-BR", "ar-SA"],
    "GB": ["en-GB"],
    "CA": ["en-CA", "fr-CA"],
    "AU": ["en-AU", "en-GB"],
    "MX": ["es-MX", "en-US"],
    "JP": ["ja", "en-US"],
    "CN": ["zh-Hans", "en-GB"],
    "DE": ["de-DE", "en-GB"],
    "FR": ["fr-FR", "en-GB"],
}

LOCALE_RE = re.compile(r"^(?:[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*|default)$")
CJK_RE = re.compile(r"[぀-ヿ㐀-鿿가-힯]")
WORD_RE = re.compile(r"[^\W_]+", re.UNICODE)


class InputError(Exception):
    pass


def char_count(text: str) -> int:
    return len(unicodedata.normalize("NFC", text))


def utf8_byte_count(text: str) -> int:
    return len(text.encode("utf-8"))


def field_length(field: str, text: str) -> tuple[int, str]:
    if field == "keywords":
        return utf8_byte_count(text), "bytes"
    return char_count(text), "characters"


def normalize_fields(raw: dict) -> dict:
    fields = {}
    for key, value in raw.items():
        alias = FIELD_ALIASES.get(re.sub(r"[\s-]", "_", str(key)).lower())
        if alias is None:
            alias = FIELD_ALIASES.get(re.sub(r"[\s_-]", "", str(key)).lower())
        if alias and isinstance(value, str):
            fields[alias] = value
    return fields


def looks_like_fields(raw: dict) -> bool:
    return any(
        FIELD_ALIASES.get(re.sub(r"[\s_-]", "", str(k)).lower())
        or FIELD_ALIASES.get(re.sub(r"[\s-]", "_", str(k)).lower())
        for k in raw
    )


def read_json(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise InputError(f"{path}: {exc}") from exc


def load_json_file(path: Path) -> dict:
    data = read_json(path)
    if not isinstance(data, dict):
        raise InputError(f"{path}: expected a JSON object")
    if isinstance(data.get("locales"), dict):
        data = data["locales"]
    elif looks_like_fields(data):
        locale = data.get("locale") or data.get("localization") or path.stem
        return {str(locale): normalize_fields(data)}
    return {
        str(locale): normalize_fields(fields)
        for locale, fields in data.items()
        if isinstance(fields, dict)
    }


def version_key(name: str):
    normalized = re.sub(r"^[vV](?=\d)", "", name)
    return [
        (0, int(p), "") if p.isdigit() else (1, 0, p.casefold())
        for p in re.split(r"[.\-]", normalized)
    ]


def read_json_object(path: Path) -> dict:
    data = read_json(path)
    if not isinstance(data, dict):
        raise InputError(f"{path}: expected a JSON object")
    return data


def load_asc_dir(root: Path, version: str | None) -> tuple[dict, str | None]:
    locales: dict[str, dict] = {}
    app_info = root / "app-info"
    if app_info.is_dir():
        for path in sorted(app_info.glob("*.json")):
            locales.setdefault(path.stem, {}).update(normalize_fields(read_json_object(path)))
    chosen = None
    versions_dir = root / "version"
    if versions_dir.is_dir():
        versions = sorted((p.name for p in versions_dir.iterdir() if p.is_dir()), key=version_key)
        if version:
            if version not in versions:
                raise InputError(f"version {version} not found under {versions_dir}")
            chosen = version
        elif versions:
            chosen = versions[-1]
        if chosen:
            for path in sorted((versions_dir / chosen).glob("*.json")):
                locales.setdefault(path.stem, {}).update(normalize_fields(read_json_object(path)))
    return locales, chosen


def load_fastlane_dir(root: Path) -> dict:
    locales = {}
    for child in sorted(root.iterdir()):
        if not child.is_dir() or not LOCALE_RE.match(child.name):
            continue
        fields = {}
        for filename, field in FASTLANE_FILES.items():
            path = child / filename
            if path.is_file():
                fields[field] = path.read_text(encoding="utf-8").rstrip("\r\n")
        if fields:
            locales[child.name] = fields
    return locales


def load(path: Path, version: str | None) -> tuple[dict, str, str | None]:
    if path.is_file():
        return load_json_file(path), "json", None
    if not path.is_dir():
        raise InputError(f"{path}: no such file or directory")
    for candidate in (path, path / "metadata"):
        if (candidate / "app-info").is_dir() or (candidate / "version").is_dir():
            locales, chosen = load_asc_dir(candidate, version)
            return locales, "asc", chosen
    for candidate in (path, path / "fastlane" / "metadata", path / "metadata"):
        if candidate.is_dir():
            locales = load_fastlane_dir(candidate)
            if locales:
                return locales, "fastlane", None
    json_files = sorted(path.glob("*.json"))
    if json_files:
        locales = {}
        for file in json_files:
            locales.update(load_json_file(file))
        return locales, "json", None
    raise InputError(f"{path}: no metadata found")


def split_keywords(text: str) -> list[str]:
    return [k.strip() for k in re.split(r"[,，、]", text) if k.strip()]


def words(text: str) -> set[str]:
    return {w.casefold() for w in WORD_RE.findall(text)}


def is_cjk_locale(locale: str) -> bool:
    return locale.split("-")[0] in {"zh", "ja", "ko"}


def check_locale(locale: str, fields: dict, issue) -> dict:
    stats = {}
    for field, limit in LIMITS.items():
        if field not in fields:
            continue
        length, unit = field_length(field, fields[field])
        stats[field] = {
            "length": length,
            "limit": limit,
            "unit": unit,
            "display": f"{length}/{limit}",
        }
        if length > limit:
            unit_label = "UTF-8 bytes" if unit == "bytes" else "characters"
            issue("error", "field_too_long", locale, field,
                  f"{field} has {length} {unit_label}; the limit is {limit} {unit}.",
                  length=length, limit=limit, unit=unit, over_by=length - limit)
    if "name" in fields and not fields["name"].strip():
        issue("error", "name_empty", locale, "name", "The app name is empty.")

    title_text = " ".join(fields.get(f, "") for f in ("name", "subtitle"))
    title_words = words(title_text)
    keyword_text = fields.get("keywords", "")
    keywords = split_keywords(keyword_text)

    if keyword_text:
        if re.search(r"[，、]", keyword_text):
            issue("warning", "keyword_fullwidth_separator", locale, "keywords",
                  "Separate keywords with ASCII commas ',' only.")
        spaces = len(re.findall(r",[ \t]+", keyword_text)) + len(re.findall(r"[ \t]+,", keyword_text))
        if spaces:
            issue("warning", "keyword_comma_spaces", locale, "keywords",
                  f"Remove spaces around commas to free {spaces} character(s).",
                  wasted_characters=spaces)

    seen: dict[str, str] = {}
    for keyword in keywords:
        folded = keyword.casefold()
        if folded in seen:
            issue("warning", "keyword_repeated", locale, "keywords",
                  f"'{keyword}' appears more than once in keywords.", term=keyword)
            continue
        seen[folded] = keyword
        kw_words = words(keyword)
        if CJK_RE.search(keyword):
            duplicate = folded in title_text.casefold()
        else:
            duplicate = bool(kw_words) and kw_words <= title_words
        if duplicate:
            issue("warning", "keyword_in_title", locale, "keywords",
                  f"'{keyword}' is already indexed from the name or subtitle.", term=keyword)
        elif folded in STOPWORDS or (kw_words and kw_words <= STOPWORDS):
            issue("warning", "keyword_stopword", locale, "keywords",
                  f"'{keyword}' is matched automatically or carries no search value.",
                  term=keyword)
    for folded, keyword in seen.items():
        if not CJK_RE.search(keyword) and folded + "s" in seen:
            issue("warning", "keyword_plural", locale, "keywords",
                  f"'{seen[folded + 's']}' is a plural of '{keyword}'; one form is enough.",
                  term=seen[folded + "s"])

    title_counts: dict[str, int] = {}
    for w in WORD_RE.findall(title_text):
        title_counts[w.casefold()] = title_counts.get(w.casefold(), 0) + 1
    for w, count in sorted(title_counts.items()):
        if count > 1 and len(w) > 2 and w not in STOPWORDS:
            issue("warning", "title_word_repeated", locale, "subtitle",
                  f"'{w}' appears in both the name and subtitle; use the space for another term.",
                  term=w)

    for field in ("name", "subtitle", "promotional_text", "description"):
        text = fields.get(field, "")
        for label, pattern in CLAIM_PATTERNS:
            if pattern.search(text):
                code = "price_or_claim_in_title" if field in ("name", "subtitle") else "unverified_claim"
                issue("warning", code, locale, field,
                      f"'{label}' is a price term or superlative; App Review rejects it in the "
                      "name or subtitle and needs proof elsewhere.", term=label)

    unique_terms = {k.casefold() for k in keywords} | (title_words if not is_cjk_locale(locale) else set())
    stats["keyword_terms"] = len(seen)
    stats["indexed_terms"] = sorted(unique_terms)
    return stats


def storefront_report(storefront: str, locales: dict) -> dict:
    indexed = STOREFRONT_LOCALES[storefront]
    present = [loc for loc in indexed if loc in locales]
    used = sum(utf8_byte_count(locales[loc].get("keywords", "")) for loc in present)
    term_owner: dict[str, str] = {}
    duplicates = []
    for loc in present:
        for term in {k.casefold() for k in split_keywords(locales[loc].get("keywords", ""))}:
            if term in term_owner:
                duplicates.append({"term": term, "locales": [term_owner[term], loc]})
            else:
                term_owner[term] = loc
    capacity = LIMITS["keywords"] * len(indexed)
    return {
        "indexed_locales": indexed,
        "present_locales": present,
        "missing_locales": [loc for loc in indexed if loc not in locales],
        "keyword_characters_used": used,
        "keyword_characters_available": capacity,
        "keyword_slot_utilization": round(used / capacity, 3) if capacity else 0.0,
        "unique_keyword_terms": len(term_owner),
        "cross_locale_duplicates": sorted(duplicates, key=lambda d: d["term"]),
    }


def validate(locales: dict, storefronts: list[str]) -> dict:
    errors: list[dict] = []
    warnings: list[dict] = []

    def issue(level, code, locale, field, message, **extra):
        entry = {"code": code, "locale": locale, "field": field, "message": message, **extra}
        (errors if level == "error" else warnings).append(entry)

    if not locales:
        issue("error", "no_locales", None, None, "No locale metadata was found.")
    stats = {loc: check_locale(loc, fields, issue) for loc, fields in sorted(locales.items())}

    fronts = {}
    for storefront in storefronts:
        report = storefront_report(storefront, locales)
        fronts[storefront] = report
        for dup in report["cross_locale_duplicates"]:
            issue("warning", "keyword_cross_locale_duplicate", dup["locales"][1], "keywords",
                  f"'{dup['term']}' is already indexed in {storefront} from {dup['locales'][0]}.",
                  term=dup["term"], storefront=storefront)
        if report["present_locales"] and report["missing_locales"]:
            issue("warning", "storefront_slots_unused", None, "keywords",
                  f"{storefront} also indexes {', '.join(report['missing_locales'])}; "
                  "add keywords there to reach more search terms.",
                  storefront=storefront, locales=report["missing_locales"])
    return {
        "ok": not errors,
        "errors": errors,
        "warnings": warnings,
        "locales": stats,
        "storefronts": fronts,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("path", help="metadata JSON file or directory")
    parser.add_argument("--version", help="version directory to read in an asc layout")
    parser.add_argument("--storefront", action="append", default=None,
                        help=f"storefront to report keyword slots for ({', '.join(STOREFRONT_LOCALES)}); "
                             "default US, repeatable")
    args = parser.parse_args(argv)
    storefronts = [s.upper() for s in (args.storefront or ["US"])]
    unknown = [s for s in storefronts if s not in STOREFRONT_LOCALES]
    try:
        if unknown:
            raise InputError(f"unknown storefront: {', '.join(unknown)}")
        locales, layout, version = load(Path(args.path), args.version)
    except InputError as exc:
        print(json.dumps({"ok": False, "errors": [{"code": "input_unreadable", "message": str(exc)}]},
                         ensure_ascii=False, indent=2))
        return 2
    result = {"layout": layout, "version": version, **validate(locales, storefronts)}
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
