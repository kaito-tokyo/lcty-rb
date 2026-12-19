# SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
#
# SPDX-License-Identifier: Apache-2.0

# The behaviour of /v1/rpc, the RPC protocol (LCTYSP-0012), and of the conversation files it writes (LCTYSP-0013).
# Each Scenario is a test of the same title in tests/backend/rpc_test.rb, whose steps are the lines below. What several
# pages at once rely on is LCTYSP-3022.

Feature: LCTYSP-3020 The RPC protocol

  /v1/rpc speaks JSON-RPC 2.0 over a WebSocket, and nothing else: a page always has one. A page declares in initialize the methods it receives and gets
  an actorId for its connection. Conversations change only at their end: one element appended after the element named,
  or the last element removed; an lcty-cmd at the end refuses every other write. Every change gets the next global
  version and one c.batch.updated with a record of every copy it changes: its c_html records go only to the connections
  that follow the conversation (c.subscribe), its c_meta and c_recordcount records to every connection that receives
  it. In the steps the servlet is mounted at /v1/rpc
  of a WEBrick server on 127.0.0.1, the allowed origin is http://allowed.test, and the conversations are written to
  c/ of the tests' data directory, with a search index and an lcty_c.sqlite of the tests' own. "A page" is a WebSocket client that sends Origin http://allowed.test; a step
  that names no page sends its request through a page of the test's own that receives no notification.

  Background:
    Given the RPC servlet mounted on a WEBrick server

  # ---- Transports ----

  Scenario: initialize answers the protocol, the version and the connection's actorId
    Given a page
    When it sends initialize
    Then the result has the protocol, the version and an actorId that is a UUID

  # Its body is read before the answer, so the connection is closed, not reset before the client reads the 405
  Scenario: POST is not a transport
    When a request is sent with POST
    Then the status is 405
    And Allow is GET

  Scenario Outline: A request of an origin that is not allowed is refused
    When a request is sent <how> with Origin <origin>
    Then the status is 403
    And the server logs that it refused the Origin <origin>, with the allowed origin "http://allowed.test"

    Examples:
      | how             | origin                    |
      | as a WebSocket  | "http://evil.example"     |
      | as a WebSocket  | "http://allowed.test:1"   |

  Scenario: GET without Upgrade is answered 426
    When /v1/rpc is requested with GET
    Then the status is 426

  Scenario Outline: A message of any length arrives whole
    Given a page
    When it sends a request of <length> bytes
    Then the response comes back

    Examples:
      | length |
      | 125    |
      | 126    |
      | 127    |
      | 65535  |
      | 65536  |
      | 600000 |

  # ---- Sessions ----

  Scenario: initialize gives each connection its own actorId
    Given two pages
    When both send initialize, and the first sends it again
    Then each has a UUID of its own, and the first keeps its one

  Scenario: rpc.discover returns the OpenRPC document of the methods the server receives
    Given a page
    When it calls rpc.discover
    Then the document's methods for the server are those initialize says the server receives

  Scenario: A page receives only the notifications it declared
    Given a page that declared it receives nothing, following a conversation
    When an element is appended to the conversation
    Then the page gets no notification

  # ---- Conversations ----

  Scenario Outline: c.create writes the head the page chose
    When a conversation is created with lang <lang>
    Then line 1 is <html lang=<lang>> and line 2 loads <scripts>
    And line 3 is a title slot of 64 bytes

    Examples:
      | lang | scripts                                |
      | "ja" | "lcty.v1.js and lcty.v1.lang-ja.js"    |
      | "en" | "lcty.v1.js only"                      |

  Scenario: c.create refuses a conversation that exists
    Given a conversation
    When it is created again
    Then the error is 5

  Scenario: Elements are appended after the element named
    Given a conversation
    When a system message is appended after null and a user message after it
    Then the file holds the two elements in that order

  Scenario: An append that names another element than the last is refused with the last id
    Given a conversation with a system message
    When a message is appended after null
    Then the error is 1 with data.last the id of the system message

  Scenario: A request sent again is recognised by the last id
    Given a conversation with a user message just appended
    When the same append is sent again
    Then the error is 1 with data.last the id of that user message

  Scenario: An lcty-cmd locks the conversation until it is unappended
    Given a conversation whose last element is an lcty-cmd
    When a message is appended after the lcty-cmd, and another lcty-cmd too
    Then both are refused with error 2
    And after c.unappend of the lcty-cmd the message is appended

  Scenario Outline: An element that breaks a rule of the format is refused
    Given a conversation
    When a message is appended with <fault>
    Then the error is 3

    Examples:
      | fault                                  |
      | the attributes out of order            |
      | an id prefix of another role           |
      | a <script> in its article              |
      | a user article other than its text     |
      | a control character in data-content    |
      | a class LCTYSP-0017 does not list      |
      | a style in its article                 |

  Scenario: A model article of the forms of LCTYSP-0017 is appended
    Given a conversation
    When a model message is appended whose article has a code block, an aligned table, a task box and a suggestion
    Then it is appended

  Scenario: The server fills in the integrity placeholder
    Given a conversation
    When a message is appended with data-content-integrity "sha384-"
    Then the attributes written have the SHA-384 of the text in base64

  Scenario: c.unappend removes only the last element
    Given a conversation with two messages
    When c.unappend names the first one
    Then the error is 1, and c.unappend of the second removes it

  Scenario: A conversation of LCTYSP-0003 is never written but its title
    Given a conversation file of LCTYSP-0003 in c/ with a user message
    When a message is appended to it and its last element is unappended
    Then both are refused with error 6 and the file has not changed
    And c.update.title still changes its title

  Scenario: A user or model message brings the search index up to date
    Given a conversation
    When a user message and a model message are appended
    Then the search index finds the round by a word of the reply
    When the model message is unappended
    Then the search index no longer finds it

  Scenario: Only the changed tail round is indexed when a reply is appended or unappended
    Given an indexed round and a tagged conversation ending in a user message and a system message
    When a long reply is appended with full decoding and full indexing disabled
    Then both rounds are searchable by their user ids and the conversation keeps its tag
    When the reply is unappended with full decoding and full indexing disabled
    Then only the earlier round remains searchable

  Scenario: Removing a duplicate tail round restores the earlier round with the same id
    Given two rounds that reuse the same user message id
    When the second reply is removed
    Then the first round is searchable again and the second one is gone

  Scenario: Appending after an external edit resyncs earlier rounds
    Given an indexed round whose reply is changed outside the server
    When the next user message is appended
    Then search sees the edited reply instead of the old one

  Scenario: An index failure after an append or unappend preserves the change and is repaired on a read
    Given a page following a conversation with a user message
    When the page appends a reply while writing the cached count fails
    Then the reply is saved and the page receives its append and count
    When the index is available and the counts are read
    Then the cached count and keyword results are repaired
    When the page unappends the reply while updating the keyword index fails
    Then the reply is removed and the page receives its unappend and count
    And reading the counts again removes the stale keyword result

  # ---- What was measured of a reply ----

  Scenario: c.stats.put records what was measured of a reply and c.stats.list returns it
    Given a conversation
    When c.stats.put records timings and usage for a model message
    Then c.stats.list returns them for its id, with client null
    And c.stats.put again replaces them

  Scenario Outline: c.stats.put refuses a bad request
    Given a conversation
    When c.stats.put is called with <params>
    Then the error is <code>

    Examples:
      | what                        | params                                   | code |
      | an id that is not a reply   | the id of a user message                 | 3    |
      | timings that are not object | timings that are a string                | 3    |
      | an unknown conversation     | a cid with no file                       | 4    |

  # A page shows what another page measured as it is recorded, and a removed reply leaves nothing in lcty_c.sqlite
  Scenario: c.stats.put is announced with a c_stats record to the pages following the conversation only
    Given a conversation with a model message, a page following it and a page following nothing
    When c.stats.put records timings for the model message
    Then the following page gets a c_stats put of cid, id, timings, usage and client, with that version
    And the other page gets nothing of it

  Scenario: Unappending a reply forgets what was measured of it
    Given a conversation whose model message has its timings recorded
    When the model message is unappended
    Then c.stats.list returns nothing

  # ---- Following a conversation ----

  Scenario: Element notifications go only to the page following the conversation
    Given two conversations and two pages, each following one of them
    When an element is appended to each conversation
    Then each page gets the c_html records of its own conversation only

  Scenario: c.subscribe tells whether the page's last element is still the last one
    Given a conversation with a system message
    When a page subscribes holding nothing, and again holding the system message
    Then the first answer is not current and the second is current

  Scenario: A c_meta record goes to every page with the meta of the conversation
    Given a page following nothing
    When a conversation is created
    Then the page gets a c.batch.updated with only version, actorId and records
    And its c_meta record has a row of only cid, lang, title, titleTypeId, updatedAt and createdAt

  # No HTML goes to a browser over /v1/rpc: a page makes the presentation from the text (LCTYSP-0012)
  Scenario: A c_html record has the tag and attributes of the element, and no HTML
    Given a page following a conversation
    When a model message whose presentation is "<article><p>Hi</p></article>" is appended
    Then its c_html record has a row of only cid, after, tag and attrs, the text in the attrs

  Scenario: One change is one c.batch.updated, without the c_html records for a page that does not follow
    Given a page following a conversation and a page following nothing
    When an element is appended to the conversation
    Then the following page gets one c.batch.updated with a c_html, a c_meta and a c_recordcount record
    And the other gets one with the same version and only the c_meta and c_recordcount records

  Scenario: c_recordcount counts every element but lcty-c
    Given a page following nothing
    When a conversation is created, a system message, a user message and an lcty-cmd are appended, and the lcty-cmd is unappended
    Then the page gets c_recordcount records of 0, 1, 2, 3 and 2
    And the file has as many lines as the last count and 4

  # ---- The cache of the counts ----

  Scenario: The count is cached in _index.sqlite whenever the file is written
    When a conversation is created, a system message and a user message are appended, and the user message is unappended
    Then the cached count is 0 after creating it, 2 after the appends and 1 after unappending

  Scenario: A conversation the cache has no count for has an unknown count
    Given a conversation with a system message whose cached count is removed
    Then its cached count is unknown, not read from the file

  Scenario: At startup the cache is filled from the files
    Given a conversation with no element and one with two, and a cache that holds neither but a count for a conversation that does not exist
    When the cache is filled as at startup
    Then it holds 0 and 2 for the two conversations and nothing for the other

  Scenario: c.recordcount.list returns every cached count with the version
    Given a conversation with no element, one with two, and one with a system message whose cached count is removed
    When c.recordcount.list is called
    Then the items are rows of only cid and count, ordered by cid, with 0 and 2 for the first two
    And the conversation whose count is not cached is not among them
    And the version is that of the last change

  Scenario: A notification names the actor that made the change
    Given two pages following a conversation
    When the first appends an element
    Then both get a c_html record with the actorId of the first

  Scenario: The notification of a page's own change comes before its response
    Given a page following a conversation
    When it appends an element
    Then it gets c.batch.updated before the response

  # ---- Lists and titles ----

  Scenario: c.list returns the meta of every conversation with the version
    Given two conversations
    When c.list is called
    Then the items hold both with their cid, lang, title, titleTypeId, updatedAt and createdAt

  # ---- The tags of conversations ----

  Scenario: t.c.list returns which conversations each tag has with the version
    Given two conversations, the first tagged "z" and "a" and the second "a" in the tag store
    When t.c.list is called
    Then the items hold z of the first, a of the first and a of the second in that order, each only tag and cid
    And the version is that of the last change

  Scenario: A change of the tags made outside /v1/rpc is one t.batch.updated with no actor
    Given a page receiving t.batch.updated and one receiving only c.batch.updated
    When the tags of a conversation are set to "a" and "b" in the tag store, then to "b"
    Then the first page gets two t.batch.updated with only version, actorId and records, the actorId null
    And their records put a and b, then delete a, and the second has the larger version
    And the other page gets no t.batch.updated

  Scenario: c.update.tags replaces the tags as one t.batch.updated with the actor
    Given a conversation whose tags are set to "a" and "b" with c.update.tags, and a page receiving t.batch.updated
    When c.update.tags sets them to "b" and "c"
    Then the result has only the version, which is that of the page's t.batch.updated
    And its records delete a, then put c, with the actorId of the request
    And t.c.list holds b and c for the conversation in that order

  Scenario: c.update.tags brings the search index up to date
    Given a conversation with a user message and a model message
    When c.update.tags sets its tags to "fish"
    Then the search index has it among the conversations tagged "fish"
    When c.update.tags sets its tags to none
    Then the search index no longer has it among the conversations tagged "fish"

  Scenario: c.update.tags changes the tags of a conversation of LCTYSP-0003
    Given a conversation file of LCTYSP-0003 in c/ created with the tag "x" and a user message
    When c.update.tags sets its tags to "y"
    Then t.c.list holds y for it and the search index has it among the conversations tagged "y" only
    When c.update.tags sets its tags to none
    Then the search index has it among the conversations tagged "x" again, and the file has not changed

  Scenario Outline: c.update.tags refuses a bad request
    Given a conversation
    When c.update.tags is called with <params>
    Then the error is <code>

    Examples:
      | what                    | params                                  | code |
      | a tag given twice       | tags "a" and "a"                        | 3    |
      | tags that are no array  | tags that are the string "a"            | 3    |
      | a tag with a space      | the tag "a b"                           | 3    |
      | an unknown conversation | the cid of no conversation and tags "a" | 4    |

  Scenario: c.delete deletes a conversation and announces it with the actor
    Given a conversation tagged "a" with a round and what was measured of its reply, and a page receiving c.batch.updated and t.batch.updated
    When c.delete is called for it
    Then its file is gone, the search index neither finds its round nor has its count, and nothing measured is kept
    And the page gets a c.batch.updated deleting its c_meta and c_recordcount, then a t.batch.updated deleting a
    And both have the actorId of the request, and the result has the version of the second

  Scenario: c.delete deletes a conversation of LCTYSP-0003, and one already gone is no error
    Given a conversation file of LCTYSP-0003 in c/ with a user message
    When c.delete is called for it twice
    Then its file is gone and neither has an error

  # ---- The tag definitions ----

  Scenario: t.list returns every tag file with the ETag of the set and the version
    Given a tag file
    When t.list is called
    Then the result has the version, the etag and the items, each with file, name, order, ops, prompt and memory
    And the etag is a quoted SHA-256 and the version is that of the last change

  Scenario: t.replace replaces the tag files as a whole and announces them with the actor
    Given the tags and the etag from t.list, and a page receiving t.batch.updated
    When t.replace sends them and a new tag file with a policy, a prompt and a memory item, with the etag
    Then the result has the version and a new etag, the one t.list gives next
    And t.list has the new tag last, with its policy, its prompt and its memory item, and the tags that were there before
    And the page gets one t.batch.updated with the version and the actorId of the request
    And its records put the new tag, then put the new etag in t_set

  Scenario: t.replace orders the tags as they were sent
    Given two tag files, and a page receiving t.batch.updated
    When t.replace sends the tags in the reverse order, with the current etag
    Then t.list lists them in that order, with the order 10, 20 and so on
    And the page's t.batch.updated puts the tags whose order changed, then the new etag in t_set

  Scenario: t.replace announces the tag files that went as deletes
    Given a tag file, and a page receiving t.batch.updated
    When t.replace sends the tags without it, with the current etag
    Then the page's t.batch.updated deletes its file from t_full, then puts the new etag in t_set

  Scenario Outline: t.replace refuses a set that is not the current one
    Given the etag from t.list, changed since by another t.replace
    When t.replace sends a new set <etag>
    Then the error is <code> with the message <message>
    And the tags are unchanged

    Examples:
      | etag              | code | message                     |
      | without an etag   | 3    | "etag must be a string"     |
      | with the old etag | 8    | "the tags have changed"     |

  Scenario Outline: t.replace refuses tag sets that are not valid
    When t.replace sends <tags> with the current etag
    Then the error is 3 with the message <message>
    And the tags are unchanged

    Examples:
      | tags                            | message                                                                                                       |
      | tags that are no array          | "body must be {\"tags\": [...]}"                                                                              |
      | the file name index.html        | "invalid tag file name \"index.html\": must be <name>.html, not index.html, and not start with . or lcty.v1"   |
      | two files with the same part    | "tag file names must be unique"                                                                               |
      | a memory item with a blank text | "memory must be an array of {id, text}"                                                                       |

  Scenario: t.memory.add adds a memory item and announces the tag
    Given a tag file with a display name in Japanese, the etag from t.list, and a page receiving t.batch.updated
    When t.memory.add sends the text "  remember this  " and the source {"conv_id": "c1"} to its file
    Then the item has a UUIDv7 id, the text "remember this", the time it was added and the source
    And t.list has the item under the tag and another etag
    And the page's t.batch.updated puts the tag with the item, then the new etag in t_set

  Scenario Outline: t.memory.add refuses what cannot be done
    Given a tag file with a memory item
    When t.memory.add is sent <request>
    Then the error is <code> with the message <message>
    And the tag file is unchanged

    Examples:
      | request                                 | code | message                                                                                        |
      | a text for an unknown file              | 9    | "no such tag file"                                                                             |
      | a text for the file name index.html     | 3    | "invalid tag file name: must be <name>.html, not index.html, and not start with . or lcty.v1"  |
      | a blank text for its file               | 3    | "text is required"                                                                             |

  Scenario: c.update.title fits the title into the slot and sends a c_meta record
    Given a conversation with a title slot of 32 bytes, and a page receiving c.batch.updated
    When its title is changed to a longer one
    Then the result and the notification have the title cut to the slot

  # ---- Who holds an lcty-cmd ----

  Scenario: c.cmd.held finds the page that holds the lcty-cmd
    Given a page that answers c.cmd.holds with true
    When another page calls c.cmd.held
    Then the result is held, with the actorId of the first page

  Scenario: A page that does not answer counts as not holding the lcty-cmd
    Given a page that receives c.cmd.holds but never answers
    When another page calls c.cmd.held
    Then the result is not held once the time to answer is over

  # ---- Pages that stop reading ----

  # ---- The server stopping (Ctrl-C, or launchd's TERM; LCTYSP-3019) ----

  # A connection is taken by the hub only after its handshake is answered: one answered as the server stops would be
  # missed by close_all and keep the server running
  Scenario: A page whose handshake is answered as the server stops is closed at once
    Given the hub has closed every connection, as the server stopping does
    When a page opens /v1/rpc
    Then it gets a close frame with the code 1001
    And it is no connection of the hub

  Scenario: When the server stops every page gets a close frame of 1001 and is let go
    Given two pages that close their end when the server closes, and a grace of 2 seconds
    When the hub closes every connection
    Then it answers 2, well before the grace is over
    And both pages got a close frame with the code 1001
    And neither is a connection of the hub any more

  Scenario: A page that keeps its connection open is dropped after the grace
    Given a page that never closes its end, and a grace of 0.3 seconds
    When the hub closes every connection
    Then it answers 1 once the grace is over
    And the page got a close frame with the code 1001, and its connection is closed

  Scenario: A page that stops reading is dropped without holding up the others
    Given a page that receives every notification, follows a conversation and never reads
    When more changes are made than its queue holds
    Then every change is answered at once, and the page's connection is closed
