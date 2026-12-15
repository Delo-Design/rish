# Translating RISH

You can contribute a single menu or an entire language. RISH loads the Russian
messages first and then applies the selected translation. **Omit untranslated
keys and files** so users see the Russian text until a translation is ready.

## Start a language

1. Fork the repository and create a branch from `RISH2`.
2. Create `lang/<code>/`. Use a short language code such as `ru` or `en`.
   The directory name becomes the value of `RISH_LANG`. Use only ASCII
   letters, digits, hyphens and underscores.
3. Add `name.txt` with the language's own name on a single line. The Russian
   file contains `Русский` and the English file contains `English`.
4. Pick a section in [lang/ru](lang/ru) and create a file with the same name
   in your directory. [lang/en](lang/en) provides a second reference.
   Start with `common.sh`, `mc_menu.sh` or the section you use most.

RISH discovers languages from `name.txt`. You only need to contribute files
inside your language directory. The standalone RC downloader embeds the same
language names and the messages from [bootstrap.sh](lang/ru/bootstrap.sh)
when it is built. Translate that file for the steps before RISH is unpacked.
If you omit it or translate only part of it, the downloader uses Russian for
missing messages and saves the selected language for the installer.

## Translate a message

The Russian entry in [php_fpm.sh](lang/ru/php_fpm.sh) reads

```bash
MSG[php.fpm.restart_one]='Перезапустить %s'
```

The [English entry](lang/en/php_fpm.sh) keeps the same key and placeholder.

```bash
MSG[php.fpm.restart_one]='Restart %s'
```

RISH supplies the service name at runtime. Keep the number and order of all
`%s` placeholders. Preserve commands, paths, configuration names and meaningful
spaces in prompts.

- Save plain UTF-8 without a BOM and use LF line endings.
- Write one assignment per line using straight single quotes around the text.
  Use a typographic apostrophe (`’`) inside a message. Blank lines and comments
  starting with `#` are welcome.
- Keep each key in its original section and use it only once. Skip empty
  translations. Leave out backslashes, control characters and percent signs
  other than `%s`. Use typographic quotes inside bookmark labels in `hotlist.sh`.
- Keep menu labels concise. The menu reserves `nomouse` and the prefix
  `default=`. Keep the English part of `mc.server` and `server.menu.language`
  so users can find the language selector.
- Only include text assignments. RISH sources approved catalogs as Bash files
  with administrator privileges. Never add commands or shell expressions.

## Check and submit

Use `bash -n` to check the syntax of each edited file without running it.
For example, from the repository root run `bash -n lang/en/php_fpm.sh`.
Open a pull request against `RISH2` and mention the language and sections
you translated. Partial translations are welcome.

Maintainers run `bash ../build/check_translations.sh --missing` in the release
workspace. The checker lives in the separate build directory and uses Python 3
to read catalogs as text. It lists missing keys and compares the sections,
keys and placeholders with Russian. Coverage counts the keys supplied.
Maintainers also review the wording and the meaning of each placeholder.

After review, test the language in **F2 → 5 → Language**. Check the selected
item, cancel with Esc, then switch languages and reopen F2. Check that the
translated entries appear, missing messages fall back to Russian and custom
bookmarks keep their names. The choice is saved in `/root/rish/rish_config.sh`
and leaves the system locale and CMS language unchanged.
