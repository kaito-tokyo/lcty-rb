<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# LCTYSP-0009: Tags and memory

- Status: Accepted
- Related: [LCTYSP-0002](LCTYSP-0002_llm-backend.md), [LCTYSP-0006](LCTYSP-0006_http-api.md), [LCTYSP-0007](LCTYSP-0007_search.md), [LCTYSP-0010](LCTYSP-0010_data-and-settings.md)
- Implementation: `lib/tag_files.rb`, `lib/tag_store.rb`, `lib/servlets.rb` (`T`), `public/js/tag-names.js`,
  `public/js/tags.js`, `public/js/pages/tag-order.js`, `public/js/pages/tag-file.js`

## Summary

Conversations can carry tags. A tag has an optional prompt and a list of memory items; before a conversation starts,
the chosen tags compose a draft of the system prompt. After that, tags are only labels for search. Memory is proposed by
the model and added only when the user approves it, or written, edited and deleted by the user in the tag editor.

## Tags

- There are no folders ([LCTYSP-0007](LCTYSP-0007_search.md)). Tags both shape a conversation and label it for filtering.
- **Tags are defined beforehand.** A tag has a display name, an optional prompt and memory, in a tag file of its own
  ([Storage](#storage-one-html-file-per-tag)). Two display names with the same file-name part are the same tag, and
  conversations refer to a tag by that part, which has no whitespace or `:` (to tell it apart from `tag:name` in
  search). The order of the tags, which each tag file holds ([Tag files](#tag-files)), is the order in which drafts
  are composed.
- **The system prompt can only be set before the conversation starts.** It is fixed by the first send and saved as the
  conversation's instructions (the cache rule in [LCTYSP-0002](LCTYSP-0002_llm-backend.md)).
- **Tags are only a hint.** Choosing tags before starting composes a draft into the system prompt field; the user may
  edit it freely. What is sent is exactly the final content of that field.
- **Adding or removing tags after the start does not change the system prompt.** Such changes only act as labels for
  search. To change the system prompt, start a new conversation (a fork inherits its source's system prompt).
- **Editing a tag's prompt later does not affect existing conversations.** They store the fixed system prompt itself, so
  edits apply from the next draft. The cache and reproducibility are preserved.
- Tags carry only a prompt and memory. The model is not tied to tags.
- Deleting a tag definition keeps the name on conversations (shown as an undefined tag).

### Composing the draft

```
draft = for each chosen tag, in definition order, joined with "\n\n":
          the tag's prompt (trimmed; omitted when empty)
          if the tag has memory:
            "# メモリ（{tag name}）\n" + one "- {text}" line per item (in the order added)
```

- The order is the definition order, not the order of clicks. The same tags and memory always give the same draft, so
  starting without edits keeps the prefix identical and llama-server's in-RAM prompt cache can apply even across
  conversations.
- Changing tags before the start recomposes the draft and replaces the field. Once the user has edited the field by
  hand it is not replaced (so their text is not lost); a "Rebuild from tags" button appears instead.
- More memory makes the first send of a new conversation heavier (prompt processing is about 450 tok/s, so 2,000 tokens
  take about 4.5 s). The tag editor (タグを編集 in the sidebar's tag menu on every page, or the button タグを編集 at the end of the new conversation page's tag list) shows an estimate of the memory size.

### The tags of a conversation

- The tags at start are `<lcty-c>`'s `data-setup-tags`, written once when the conversation is created;
  `lcty-setup`'s `data-instructions` holds the system prompt actually sent. The two are not guaranteed to correspond (tags are a hint).
- **Changing tags later does not touch the conversation file.** The new tags are kept in `lcty_t.sqlite`, table
  `t_has_many_c`: which conversations each tag has, one row per tag and conversation (`tag`, `cid`, and `at`, when the
  conversation's tags were set), each conversation's rows in the order its tags were given. The current tags are those
  rows; a conversation with none has no tags, except a file of [LCTYSP-0003](LCTYSP-0003_conversation-file.md) not yet
  converted, which then has `data-setup-tags` (a conversation of
  [LCTYSP-0013](LCTYSP-0013_conversation-file-lcty-msg.md) has its tags only here, written when it is created).
  Deleting a conversation deletes its rows. Tag names need not be defined (an undefined one shows as such), and
  renaming a tag definition does not rename it in conversations.
  - Format 4 of `lcty_t.sqlite` replaced `conversation_tags` (the tags as a JSON array per conversation) with
    `t_has_many_c`, converting its rows. A row of `conversation_tags` with no tags becomes no row, so an unconverted
    file of LCTYSP-0003 whose tags had been removed shows `data-setup-tags` again (and `tools/convert.rb` gives it
    those).
  - Every change of the rows is announced to the pages as one `t.batch.updated`, and `t.c.list` of `/v1/rpc` reads
    them all ([LCTYSP-0014](LCTYSP-0014_browser-sync.md)).
- The page sends a change with `c.update.tags` of `/v1/rpc` ([LCTYSP-0012](LCTYSP-0012_rpc-protocol.md)), which the
  server stores in `lcty_t.sqlite`; the search index (`conv_tags`) follows it. It is the only way to change them: the
  `tags` line of the HTTP API (`POST /v1/conversations/:id/lines`) is gone ([LCTYSP-0006](LCTYSP-0006_http-api.md)).
- **For now the header shows the tags at creation** (`data-setup-tags`), also after a change; the current tags live in
  `lcty_t.sqlite`, and the sidebar and search use them ([LCTYSP-0005](LCTYSP-0005_page-and-elements.md)).
- Not adopted: appending an `lcty-tags` line to the file on each change. Tags are a hint for search and memory, not
  part of the record of the conversation, and keeping them out of the file keeps the file append-only for messages.
- A fork inherits its source's instructions and current tags ([LCTYSP-0004](LCTYSP-0004_editing.md)).

## Memory

- **A tag has memory:** a bullet list of what conversations with that tag should remember.
- **What to remember is instructed by the tag's prompt.** The UI has no memory policy of its own (for example, a "ruby"
  tag's prompt can say "remember the design decisions made and the constraints discovered").
- **Memory is proposed by the model and added only when the user approves.** It never grows by itself.
- **The user can also add, edit and delete memory items freely** in the tag editor (the tags dialog and a tag's page):
  "+ Add a memory item" (＋ メモリを追加) appends a blank item with a new UUIDv7 id, each item has its Delete, and
  all of it takes effect on Save, through replace-all; blank items are left out, and the server gives a new item its
  `at`. The memory section is open on a tag's page, and in the dialog when the tag has at most five items.
- **Memory enters the system prompt draft when a conversation starts.** After the start it is fixed; new memory does not
  change that conversation's system prompt.

### Proposal flow

```
User:          presses "Propose memory" in a conversation (never automatic)
UI → llm:      the current conversation (instructions + whole history) plus one temporary user message:
                 "From this conversation, propose what should be added to the memory of these tags, following the
                  system prompt's policy. Tags and current memory: … (do not propose duplicates)"
               text.format (JSON Schema) constrains the reply to {proposals: [{tag, text}]}
llm → UI:      the proposals
UI:            shows each proposal with accept / edit and accept / discard
UI → storage:  t.memory.add of /v1/rpc for each accepted one
```

- **The temporary message is never saved** and does not enter the history.
- **It is sent as a continuation for cache reuse.** It uses the same instructions and history as a regular reply, then
  appends the temporary message. The JSON Schema is an output constraint outside those messages. The chat template and
  llama-server's available checkpoints determine how much of the prefix can be reused
  ([LCTYSP-0002](LCTYSP-0002_llm-backend.md)).
- Gemma 4 can use the entire generation limit on reasoning before emitting any JSON. The proposal request sets
  llama-server's `reasoning_budget_tokens` to 256 so the reasoning sampler can end thinking and start the constrained
  answer within the generation budget. The chat template keeps the server's thinking setting. If generation still
  ends incomplete or the stream closes without a completion event, the UI reports that the proposal did not finish.
- The targets are the conversation's current tags (including labels added after the start).
- Proposals only add items. Rewriting or removing existing items is not proposed; the user tidies memory in the tag
  editor.

## Storage: one HTML file per tag

Tag definitions and memory are one HTML file per tag (implemented on 2026-11-08, with the browser copy `t_full` and its
worker `lcty.v1.t.worker.cjs`, through which every page reads and changes the tags). Before, they were the tables `tags`
and `memory` of `tags.sqlite`; that design is in git.

Scope: tag definitions (name, prompt, order) and memory, and how conversations refer to tags
([below](#conversations-refer-to-tags-by-the-file-name-part)). The current tags of conversations stay in
`lcty_t.sqlite`, formerly `tags.sqlite` ([below](#tagssqlite-only-conversation_tags-remains-no-conversion)), now in
`t_has_many_c`.

### Tag files

- **One file per tag:** `$LCTY_DATA_DIR/t/<file-name part>.html`.
  - The file-name part is derived from the display name (below). Two names with the same file-name part are the same
    tag; the browser rejects a second definition with the same part.
  - **The browser always sends tags in this file-name form** (`ruby.html`), never as a bare display name.
- **The order of the tags is inside the files:** `data-order` of `<lcty-t>` ([Tag file markup](#tag-file-markup)), a
  non-negative integer. The server writes it from the order of the set replace-all was sent, in steps of 10 (`10`,
  `20`, …), so a tag can be put between two others by hand. Tags are composed into the draft, listed and returned in
  this order; a file without `data-order` (put in `t/` by hand, or without `<lcty-t>`) comes after those with one, and
  ties go by file name. Reordering rewrites the files' contents, never their names, so a tag's file, its page's URL
  and its key in the browser's copy stay the same.
  - Until 2026-11-24 the order was a 5-digit prefix of the file name (`00010-ruby.html`), and every reorder renamed
    the files. The server renames such files at startup ([below](#numbered-tag-files-are-renamed-at-startup)).
- **The display name is stored inside the HTML.** It keeps its case as the user typed it (after NFC), which the file
  name cannot give back (it is lowercased and escaped). The prompt and the memory items are stored in the same file.
  The server writes the markup ([below](#the-server-writes-the-html)) in the form of
  [Tag file markup](#tag-file-markup).
- Files in `t/` that do not match the tag file pattern (for example the temporary files below) are ignored.
- A file that matches the pattern but has no `<lcty-t>` is still a tag, marked invalid
  ([below](#tag-files-without-lcty-t)).

#### Numbered tag files are renamed at startup

When the server opens `t/` it renames each file of the old form `NNNNN-<part>.html` to `<part>.html`, under the
exclusive lock on `t.lock`. A file with `<lcty-t>` is rewritten with `data-order` set to its number (`00010` → `10`),
so the order is kept; a file without `<lcty-t>` is only renamed (it then has no order and goes last). A file is left as
it is, with a warning, when the new name is already taken or is not a tag file name (`index`, a part starting with `.`
or `lcty.v1`); it is then no longer listed. References from conversations are the part already, so none changes.

#### Tag files without `<lcty-t>`

The server always writes `<lcty-t>`, so such a file only appears when someone puts a file in `t/` by hand or breaks one
while editing it. It is not dropped, because `t/` is data the user owns: the server never rewrites or deletes it
unasked.

- **Get-all lists it** with a warning, as `{file, name, ops: [], prompt: "", memory: [], invalid: true}`. `invalid`
  is present only on such a tag.
  - The name comes from the file name, as far as the file name tells it: the file-name part with its `~xx` escapes
    undone (`c~23.html` gives `c#`). This is mechanical, not Unicode processing: a display name cannot contain
    `~`, so `~` followed by the two hex digits of an escaped symbol is always an escape. The case and the form the user
    typed are not in the file name, so the name is lowercase like the part. The browser composes it to NFC with the
    file name.
- **Replace-all keeps it as it is** when the browser sends it back with `invalid: true`: the file is neither written
  nor deleted, and the other fields of that entry are not read. Only a listed file without `<lcty-t>` can be kept so;
  sending `invalid: true` for any other file is 400. Another tag of the set may not be written over a kept file (for
  example under a name the file system takes as the same file), which is 400 too. Left out of the set, the file is
  deleted like any other tag file: deleting it is asked for.
- **Add-memory refuses it** with 409 and leaves the file unchanged.
- **In the browser** the tag keeps its file name. The tag editor shows it with its name and a note that the file cannot
  be read, without fields to edit; it can be deleted there. The reorder page does not list it, and saving sends it back
  unchanged. A memory proposal leaves it out, as an undefined tag. Its prompt and memory are empty, so it adds nothing
  to a draft.

#### Tag file pages

- **The tag files are served** at `/t/<part>.html`, beside the reorder page `/t/`, as they are, as a
  conversation file is at `/c/<id>.html`. Only a name that passes the file-name check of replace-all and is a file in
  `t/` is served; anything else is 404. A file without `<lcty-t>` is served too.
- **The screen is the tag editor** of the tags dialog, for that tag alone: its name, prompt and memory, its Delete
  button, Discard changes and Save, but not "+ New tag". `<lcty-t>` (in `lcty.v1.cjs`) makes the file a page with the
  sidebar and shows the tag read-only from the file's own elements; the page's features (`/t/tag-file.js`) replace that
  with the editor, which reads the tag from the browser's copy by the file name of the page
  ([LCTYSP-0005](LCTYSP-0005_page-and-elements.md)).
- **The prompt field is large,** in the dialog and on the page alike: at least 12 lines, growing with its text up to
  70% of the window where the browser supports `field-sizing: content` (else it scrolls), and resizable by the user.
- **Saving is the same replace-all** as the dialog's (`t.replace` with the etag), with the other tags sent back
  as they are. A rename gives the tag a new file, so the page moves to the new file's URL; deleting it saves at once
  and moves to the reorder page.
- **The reorder page, the sidebar's tag menu and the new conversation page's tag list link** each tag to its file
  (the menu with 編集 beside the tag's name, which itself searches by the tag; the tag list with a ⚙︎ button beside each tag;
  [LCTYSP-0005](LCTYSP-0005_page-and-elements.md)). The tags dialog and the conversations' tag chips do not (not
  adopted for now).

### Tag file markup

```html
<!DOCTYPE html>
<html lang="ja">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<script src="lcty.v1.js"></script>
<script src="lcty.v1.lang-ja.js"></script>
<link rel="stylesheet" href="lcty.v1.css" />
</head>
<body>
<lcty-t data-tag="タグ名" data-order="10">
<lcty-tagop data-tag="タグ名" data-type="add-memory" data-content="一段落にまとめて"></lcty-tagop>
<lcty-system data-tag="タグ名" data-content="# 指示"></lcty-system>
<lcty-memory id="t-mem-0190…" data-tag="タグ名" data-at="…" data-source-conv="…" data-source-msg="…" data-content="メモリ1"></lcty-memory>
<lcty-memory id="t-mem-0190…" data-tag="タグ名" data-at="…" data-content="メモリ2"></lcty-memory>
</lcty-t>
</body>
</html>
```

- **Not append-only.** Unlike a conversation file ([LCTYSP-0003](LCTYSP-0003_conversation-file.md)), a tag file is
  always rewritten whole (replace-all, add-memory), so `<lcty-t>` is an ordinary element closed with `</lcty-t>`, and
  the order of the lines carries no history.
- **The header** is the same as a conversation file's: `lcty.v1.js`, `lcty.v1.lang-ja.js` and `lcty.v1.css` by relative
  paths, so the file opens on its own (see [the assets](#lcty-v1-assets-in-every-directory) below).
- **`<lcty-t>`** wraps the tag. `data-tag` is the display name (NFC, case kept), the one place the name is stored.
  `data-order` is the tag's place in the order ([Tag files](#tag-files)): ASCII digits, at most 9 of them. A reader
  takes any other value as no order.
- **Every child repeats `data-tag`,** with the same value, so each element says which tag it belongs to on its own (for
  example when elements of several tags are shown together). The server writes the same name everywhere; a reader uses
  `<lcty-t>`'s.
- **`<lcty-tagop>`: a policy for an operation on the tag.** The decision is that a tag file can carry these elements.
  `data-type` names the operation and `data-content` is the instruction for it; `add-memory` is the memory proposal
  policy (what conversations with this tag should remember and how to write it). At most one `<lcty-tagop>` per
  `data-type`; it is omitted when there is no policy. `data-type` is lowercase letters, digits and `-`; unknown types
  are ignored (and not kept when the server rewrites the file).
  - How the existing [proposal flow](#proposal-flow) uses the `add-memory` policy (instead of, or together with, the
    tag's prompt) is adjusted later.
- **`<lcty-system>`: the tag's prompt,** the part it contributes to the system prompt draft. At most one; omitted when
  the prompt is empty.
- **`<lcty-memory>`: one memory item,** in the order added. `data-content` is the text. `id` is `t-mem-` followed by the
  item id (a UUIDv7 for new items), so it can sit in a URL fragment and never collides with other ids. `data-at` is
  when it was added. `data-source-conv` and `data-source-msg` are the conversation and its last message it was proposed
  from (omitted when there is none).
- **Text strings** (`data-tag`, `data-content`) follow the conversation file's rule: when a string contains characters
  XML cannot represent, it is written as `name-base64` instead
  ([LCTYSP-0003](LCTYSP-0003_conversation-file.md#characters-xml-cannot-represent)). The display name cannot contain
  them (category C is forbidden), so in practice only `data-content` can.
- **No presentation children** for now: the elements are empty, and what is shown comes from `lcty.v1.cjs` (`<lcty-t>`,
  [Tag file pages](#tag-file-pages)).
- **The JSON of the API** mirrors the markup:
  `{file, name, order, ops: [{type, content}], prompt, memory: [{id, text, at, source?}]}`
  ([LCTYSP-0006](LCTYSP-0006_http-api.md)). `order` is `data-order` as a number, or `null` without one; get-all gives
  it, and replace-all ignores it (the order is the order of the set sent).

#### lcty.v1 assets in every directory

- Every directory that holds HTML has its own `lcty.v1.*`, so a page or file refers to them by name alone
  (`lcty.v1.js`). In the data directory: `$LCTY_DATA_DIR/` (the root), `c/` and `t/` get copies at startup
  ([LCTYSP-0010](LCTYSP-0010_data-and-settings.md)). On the site, `/c/` and `/t/` redirect those names to the one copy
  in `/lcty.v1/` ([LCTYSP-0005](LCTYSP-0005_page-and-elements.md)).

### Character handling is the browser's

All Unicode-aware processing (normalization, case mapping, character categories) happens in the browser. Ruby passes
names through untouched and applies only mechanical checks; it uses no Unicode tables (Ruby 2.6's are old, and two
implementations could disagree).

**Display name (checked by the browser):**

- NFC-normalized, then 1–40 code points.
- Forbidden: every character of Unicode general categories Z (separators, including spaces) and C (controls, format
  characters, private use, surrogates, unassigned), and the ASCII characters ``: ; / " ' ` ~ \ |``.
  - `:` keeps `tag:name` in search unambiguous; `/ \ :` and `" |` are path separators or reserved on common file
    systems; `~` is the escape character of the file-name part, so a name never contains a literal one.
  - Category Cf includes ZWJ, so emoji ZWJ sequences cannot be used in names. Category Cn depends on the browser's
    Unicode version, so a character newer than the browser is rejected there.
- Case is kept in the display name.
- **Reserved:** a name whose file-name part (below) is `index`, or starts with `.` or `lcty.v1`. Such a file would be
  the reorder page (`/t/index.html`), a hidden or temporary file, or a name `/t/` redirects to `/lcty.v1/`.

**File-name part (derived by the browser):**

```js
let part = name
	.normalize("NFC")
	.toLowerCase()
	.replaceAll("ς", "σ")
	.normalize("NFC");
part = part.replace(
	/[!#$%&()*<>?[\]^{}]/g,
	(c) => "~" + c.charCodeAt(0).toString(16).padStart(2, "0"),
);
```

- NFC → lowercase (JavaScript `toLowerCase`, with final sigma `ς` mapped to `σ` so that where a sigma stands does not
  change the result) → NFC again (lowercasing can denormalize).
- Then the ASCII symbols `! # $ % & ( ) * < > ? [ ] ^ { }` are escaped as `~` plus two lowercase hex digits:
  `C#` → `c~23`, `100%` → `100~25`, `Ruby` → `ruby`. These characters have meaning in shells, URLs, globs or Windows
  file names. Non-ASCII characters are left as they are.
- **Lowercasing makes the files work on case-insensitive file systems** (APFS and HFS+ by default, NTFS): `Ruby` and
  `ruby` would otherwise be one file there and two files elsewhere.
- Typical names stay far below the 255-byte limit that Ruby checks; escaping triples an ASCII symbol, and lowercasing
  lengthens a few characters (such as `İ`).

**Checks in Ruby (mechanical only),** for each file name in a request:

- ends with `.html`, with a non-empty part before it;
- does not start with `.` or `lcty.v1`, and is not `index.html`;
- contains no `/`, `\`, `:` or NUL;
- at most 255 bytes, and valid UTF-8;
- the names are unique within the request, compared byte by byte.

Ruby does not normalize, lowercase or otherwise rewrite names; what it writes is exactly what the browser sent.

**Notes:**

- NFC replaces CJK compatibility ideographs (those in U+F900–U+FAFF and U+2F800–U+2FA1F that have a canonical
  decomposition) with the unified ideographs. A user who typed a compatibility ideograph sees the unified one after
  saving.
- HFS+ stores file names decomposed (NFD-like). A name the server reads back from `t/` may therefore not be byte-equal
  to the NFC name the browser sent. The browser NFC-normalizes names it receives before comparing them with its own.
  The server must not rely on byte equality between names it wrote and names it lists either (see "Replace all").
- Possible later addition: the server reports the file system's behaviour (case and normalization sensitivity) to the
  browser, for example by probing `t/` at startup, so the browser can warn about names that would collide there.

### API: get-all and replace-all

Only two operations exist, as methods of `/v1/rpc` ([LCTYSP-0012](LCTYSP-0012_rpc-protocol.md)); before 2026-11-15
they were `GET` and `PUT /v1/tags` of the HTTP API ([LCTYSP-0006](LCTYSP-0006_http-api.md)):

- **Get all (`t.list`):** list `t/`, read every tag file, return them in the order of the tags, with the set's ETag and the
  global version they belong to. Takes the shared lock.
- **Replace all (`t.replace`):** the browser sends the complete set of tag files. Under the exclusive lock the server
  1. checks every file name (above) and rejects the whole request, writing nothing, if one fails;
  2. writes each file, with `data-order` from its place in the set (10, 20, …), to a temporary file in `t/` (a name the
     listing ignores, starting with `.`) and renames it into place;
  3. deletes the tag files that were in `t/` before and are not in the request. A file the server has just written is
     never deleted, even when its listed name is not byte-equal to the requested one (HFS+); the server checks this
     mechanically, for example with `File.identical?` against the files it wrote.
- **Locking:** `flock` on `$LCTY_DATA_DIR/t.lock`, exclusive for replace-all, shared for get-all. The lock is global
  (one for all tags).
- **The server has no reorder or rename feature.** Reordering, renaming and editing all send a new complete set
  computed by the browser. The one per-tag operation is adding a memory item
  ([below](#adding-memory-has-its-own-method)).
- Get-all returns an ETag and replace-all requires it
  ([below](#concurrent-tabs-the-etag-crashes-are-accepted)).
- **Every change is announced** as one `t.batch.updated` ([LCTYSP-0014](LCTYSP-0014_browser-sync.md)) with the actor
  that made it: a `t_full` delete (`{file}`) for each file that went, a put (the tag) for each that came or changed,
  then the `t_set` put of the new ETag. A change made outside the server (a file edited by hand) is not announced: it
  is seen at the next `t.list`.

### In the browser: t_full, like c_meta

Tags are handled in the browser the way the conversation meta is (`c_meta`,
[LCTYSP-0010](LCTYSP-0010_data-and-settings.md)), and since 2026-11-15 follow the server the same way, over the tab's
`/v1/rpc` connection ([LCTYSP-0014](LCTYSP-0014_browser-sync.md)):

- **IndexedDB `lcty_t`, stores `t_full` and `t_set`** (derived; they can be dropped at any time): a copy of `t.list`,
  every tag in full (`file`, `name`, `order`, `ops`, `prompt`, `memory`), together with the set's ETag. "Full" as opposed to
  `c_meta`'s head lines only: a tag file is small and every reader needs all of it.
  - **`t_full` is row-oriented, like `c_meta`:** one row per tag file, the tag as `t.list` gives it, with the key path
    `file` (NFC-normalized; so is the `name` of an invalid tag, which comes from the file name). Key order is file-name
    order, not the order of the tags: the worker's `get` sorts the rows by `order` as the server does (no order
    last, ties by file name). A reorder puts every row again with its new `order`; the keys stay.
  - **`t_set` holds the set's ETag,** one record under the key `"set"`, `{etag}`: the ETag is the whole set's, so it
    is not a row.
  - **The two stores are one copy:** they are always written and read in one transaction (`replace` clears the rows,
    puts every tag and the ETag; `apply` writes the records of `t_full` and `t_set` of one notification; `get` reads
    both), so the rows and the ETag are always the same set. The copy's row in the store `sync` (`{store: "t_full",
    boot, seq}`) is the version it was brought to, under the version rule of
    [LCTYSP-0014](LCTYSP-0014_browser-sync.md); a copy without it has never been filled, whatever its stores hold.
  - Version 1 held the set as one record `"set"`, `{tags, etag}`, in `t_full` with out-of-line keys. Since the copy is
    derived, an upgrade drops every store and recreates them empty, and the next read fills them; nothing is converted.
- **One database per resource:** `lcty_c` for what is derived from `c/` (store `c_meta`) and `lcty_t` for what
  is derived from `t/` (stores `t_full` and `t_set`), in line with `/c/` and `/t/` on the site and `c/` and `t/` in the
  data directory.
  - Each database has exactly one piece of code that opens it with a version and defines its schema
    (`lcty.v1.c.worker.cjs` for `lcty_c`, `lcty.v1.t.worker.cjs` for `lcty_t`). The workers have no imports,
    so a shared database would mean the same version and schema written in two places, and one worker's upgrade could
    be blocked by the other's connection. Separate databases can also be dropped one at a time. The two copies never
    need to be read in one transaction.
  - **The same pattern for both:** each worker is also the only code that opens its database, readers included, and
    neither sends a request: the page reads over its connection and posts what it got. `lcty.v1.c.worker.cjs` has the
    operations `replace`, `apply` and `get` ([LCTYSP-0010](LCTYSP-0010_data-and-settings.md),
    [LCTYSP-1001](LCTYSP-1001_lcty-c.feature)); `js/api/meta-db.js` and `lcty.v1.cjs` read `c_meta` through it.
    `lcty.v1.t.worker.cjs` keeps the tag definitions (`t_full` and `t_set`) and the tags of conversations
    (`t_has_many_c`) with the same `replace` and `apply` ([LCTYSP-0014](LCTYSP-0014_browser-sync.md)).
- **The name is the resource's, as the server's files are:** `lcty_<resource>` (`lcty_c`, `lcty_t`), cut at the
  same grain as the server's SQLite files `lcty_<resource>.sqlite`
  ([LCTYSP-0015](LCTYSP-0015_schema-versions.md)). What is stored is versioned by the database's own version, an
  integer: a change of what is stored raises it, and the upgrade drops the stores and recreates them empty (nothing is
  converted; the next read fills them from the server). `lcty_c` (version 1) and `lcty_t` (version 2) are the names
  and versions these databases had before they were named after the version of the files for a time; a database left
  from then is opened again as it is. Those of that time (`lcty_v1_c`, `lcty_v1_t`) and the older `lcty` are left as
  they are, as copies nothing reads.
- **Every asynchronous operation on the copies of the tags is one worker:** `lcty.v1.t.worker.cjs`, a classic worker
  script with no imports like `lcty.v1.c.worker.cjs`, and the only code that opens `lcty_t` (readers included).
  `js/api/lcty-t.js` starts one per tab.
- **The workers are RPC servers that run as a `Worker` or as a `SharedWorker` alike:** both `lcty.v1.c.worker.cjs` and
  `lcty.v1.t.worker.cjs` set the global `onmessage` (which a `Worker` uses) and `onconnect` (which a `SharedWorker` uses,
  giving each port the same handler). A message `{id, op, payload}` is answered on the port it came from (the worker
  itself, or the `SharedWorker`'s port: the event's `target`) by `{id, result}`, or on a failure by `{id, errorType}`:
  `"unknownOperation"` for an `op` the worker does not have; `"error"` with `error` (the `Error` itself, as the
  structured clone keeps it); or `"errorMessage"` with `errorMessage` (the error as text) when the error cannot be
  posted. A message without an `id` cannot be answered. Classic scripts, not module workers, so a top-level `var` sets
  the global handler. Errors are posted, not thrown, since a rejection inside an async message handler does not
  reliably reach the page as the `Worker`'s `error` event; that event is left for a worker that could not be loaded
  ([LCTYSP-1001](LCTYSP-1001_lcty-c.feature), [LCTYSP-1021](LCTYSP-1021_lcty-t.feature)). The messages of
  `lcty.v1.c.worker.cjs` also carry the `endpoint` of the site's `v1/`; those of `lcty.v1.t.worker.cjs` no longer do,
  since it sends no request.

  | `op`           | `payload`                       | What the worker does                                                       | `result`              |
  | -------------- | ------------------------------- | -------------------------------------------------------------------------- | --------------------- |
  | `get`          | none                            | reads the rows of `t_full` (in the order of the tags) and the ETag         | `{tags, etag, stale}` |
  | `replace`      | `{store, version, rows, etag?}` | replaces the copy `t_full` (with the ETag) or `t_has_many_c`, unless newer | `{applied}`           |
  | `apply`        | `{version, records}`            | writes the records of one `t.batch.updated` into each copy that is older   | `{applied: [copies]}` |
  | `get_has_many` | none                            | reads the rows of `t_has_many_c`                                           | `{rows, stale}`       |
- **The changes go over the tab's connection,** not through the worker: `js/api/lcty-t.js` sends `t.replace` with the
  ETag the caller read the tags with (the one `getTags` returned with the tags the user edited, not the copy's: the
  copy may have been brought to a newer set meanwhile, and sending its ETag would let the save overwrite a change the
  user never saw) and `t.memory.add`. The server announces the change before it answers, so the copy is written
  before a `getTags` called after the change in the same tab. When a change fails, the lists are read again (the
  server's set may have changed) before the error is passed on.
- **In a tab the operations of the worker run one at a time,** in the order they were made (`js/api/lcty-t.js` chains
  them), so an older read never overwrites a newer copy in this tab and a `get` after a change sees it. Tabs share the
  copy (the same database), and the version rule keeps an older read or notification from overwriting a newer one.
- **When the copy is read whole:** whenever the tab's connection opens (the first time and after every reconnection;
  `js/ui/sidebar.js` reads `t.list` and `t.c.list` with the lists of conversations), when a page comes back from the
  back/forward cache (`pageshow` with `persisted`), where no script runs anew, and by the first `getTags` on a copy
  never filled. A tag file edited by hand shows then. The reorder page and the page of a tag file, which edit the set,
  read it whole before they show it, so they start from the server's.
- **Readers** go through the worker's `get`: the tag editor, the tag choice on the new conversation page, the
  conversation page, the memory dialog and the reorder page, and the display of references (part → display name):
  - **the header** (`<lcty-c>`'s chips) gets `data-tag-defs` and `data-tag-names` from the conversation page;
  - **the sidebar's list** (`<lcty-conv-list>`) gets the same two attributes, from `<lcty-sidebar>` itself as soon
    as it is in the document (the worker's `get`, found at `../lcty.v1/lcty.v1.t.worker.cjs` from the page, so the names are
    there with the first view of the list; a copy never filled is left to the module) and from `js/ui/sidebar.js` once
    the module has read the tags and whenever the copy changes. A chip shows the display name and keeps its reference
    in `data-tag`;
  - **`tag:` in search** needs no copy: the search panel derives the part from what was typed (`tagPart`), which
    gives the same part for a display name and for the part itself (`tag:C#` and `tag:c~23`). A click on a chip, in
    the header or the list, puts the shown name into the search box.
- **When a save is refused as changed** (`TAGS_CHANGED`: the set was changed elsewhere since the caller's `getTags`)
  the lists have already been read again, so the page reads the new set with `getTags` and the user redoes the edit on
  it.
- No `localStorage` snapshot for now.

### Reordering has its own page

- Reordering moves to a separate page at `/t/` ([LCTYSP-0005](LCTYSP-0005_page-and-elements.md)). The tag editor loses its
  ↑↓ buttons; a tag added in the editor goes last.
- The reorder page shows the tags in their current order, lets the user move them, and on save sends replace-all with
  the tags in the new order, their files and contents unchanged; the server gives them their new `data-order`.
- Draft composition ([above](#composing-the-draft)) uses the order of the tags instead of the `position` column.

### The server writes the HTML

- The browser sends and receives JSON; the server builds each tag file's HTML from it and parses the files back into
  JSON for get-all, as it does for conversation files ([LCTYSP-0003](LCTYSP-0003_conversation-file.md)). The markup
  and its escaping live in one place (Ruby), and the server can vouch for what is in `t/`.
- The server still does no Unicode processing: the display name, prompt and memory text are stored exactly as sent
  (HTML-escaped), and the file name is the one the browser sent.
- Memory items keep their `id` and `at` through replace-all; an item without `at` gets the current time.
- Not adopted: the browser writes the HTML and the server stores the bytes. The markup would live in JavaScript and the
  server could not vouch for the content.

### Adding memory has its own method

- Accepting a proposal uses a small add-memory method, `t.memory.add` of `/v1/rpc`
  ([LCTYSP-0012](LCTYSP-0012_rpc-protocol.md)), that names the tag by its file name (`ruby.html`, as get-all
  returned it). Under the exclusive lock on `t.lock`, the server reads that one file, appends the item (assigning `id`
  and `at`), and writes the file back via a temporary file and a rename, keeping its `data-order`. A file that does
  not exist (for example renamed or deleted by another tab) is refused (error 9), and the browser gets all again.
- It changes the set, so it changes the set's ETag (below): a tab that loaded the tags before the addition cannot
  replace-all over it without getting all again.
- Not adopted: adding memory through replace-all. Every addition would rewrite every file and could undo another tab's
  edits to other tags.
- Adding by hand, editing and deleting memory items stay in the tag editor and go through replace-all.

### Renaming is not a rename

- A rename changes the file-name part, so the tag becomes a different file: the browser sends the new file (carrying
  over the prompt and memory) and leaves out the old one, which replace-all deletes. The server has no notion of a
  rename.
- Conversations that refer to the old name show it as an undefined tag, as they do today after a rename.
- Not adopted: a stable id (for example a UUIDv7) inside each tag file that conversations refer to. It would need the
  id in conversation files or `conversation_tags` and a mapping for `tag:name` in search.

### Concurrent tabs: the ETag; crashes are accepted

- Get-all returns an ETag for the whole set of tag files, computed by the server under the lock from the listed file
  names and their contents (so a change made outside the server also changes it).
- Replace-all requires that ETag (`etag` of `t.replace`; before, `If-Match` of `PUT /v1/tags`). When another tab (or
  an add-memory request) has changed the set in between, it is refused (error 8, `TAGS_CHANGED`) and writes nothing;
  the browser gets all again and the user redoes the edit on the new state. A request without an etag is refused as
  invalid (error 3). A successful replace-all returns the new ETag.
- **A crash during replace-all is accepted:** it can leave a mix of old and new files. Each file itself is whole, thanks
  to the temporary file and rename.
- Not adopted for now: writing the whole set to `t.new/` and swapping directories with recovery at startup. It can be
  added later without changing the API.

### Conversations refer to tags by the file-name part

- **Every reference from a conversation is the file-name part** (`C#` → `c~23`, `Ruby` → `ruby`):
  `data-setup-tags` of new conversations, the rows of `conversation_tags`, the search index (`conv_tags`) and
  `tag:` in search. It does not change when tags are reordered.
- **The browser converts, Ruby compares bytes.** The browser derives the part from what the user chose or typed
  (`tag:C#` is sent as `tag:c~23`), so `C#` and `c#` are one tag in search without Ruby lowercasing or normalizing
  anything. `convs_with_tags` stays a byte comparison.
- **Display:** the browser shows a reference with the display name of the tag file whose part it is. A reference with
  no tag file (a deleted or renamed tag) is an undefined tag and shows as the part itself.
- **Ruby checks references mechanically** (in `tags` lines and `data-setup-tags`): valid UTF-8, no whitespace or
  control characters (`data-setup-tags` is space separated), no `/`, `\` or `:`, and at most 250 bytes (255 minus
  `.html`). Like file names, it does not rewrite them.

### tags.sqlite: only conversation_tags remains; no conversion

- **The `tags` and `memory` tables of `tags.sqlite` are abolished at once, without conversion.** The server no longer
  reads or writes them; a migration (`PRAGMA user_version`) drops them. Existing tag definitions and memory are not
  carried over to `t/`: tags start empty and are defined again in the tag editor.
- **`conversation_tags` stays in `tags.sqlite`,** which then holds only that table: the current tags of each
  conversation after a change, as before. The file is now `lcty_t.sqlite`: the server renames `tags.sqlite` to it at
  startup, its format kept ([LCTYSP-0015](LCTYSP-0015_schema-versions.md)). Format 4 later replaced the table with
  `t_has_many_c` ([above](#the-tags-of-a-conversation)).
- **Existing references are not converted** either. `data-setup-tags` in existing conversation files and existing rows
  of `conversation_tags` keep the display names they were written with. Where such a name equals the part of a new
  tag (lowercase names without the escaped symbols, such as `ruby`), it refers to that tag; otherwise it shows as an
  undefined tag, until the conversation's tags are changed.
- Not adopted: converting the old tags in the browser or with a one-off script.

Tag files are served at `/t/<part>.html`, beside the reorder page, as the page of the tag
([Tag file pages](#tag-file-pages)). Not yet discussed: how the proposal flow uses the `add-memory` policy (adjusted
later).
The data directory is described in [LCTYSP-0010](LCTYSP-0010_data-and-settings.md), and the changes to the backend tests
are noted at the top of [LCTYSP-3005](LCTYSP-3005_tag-store.feature).
