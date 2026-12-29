---
name: open-items
description: Work through what is left to do in this session, from the open items kept by Agent Companion. Add "list" to only see where they stand, or say which ones to handle.
argument-hint: "[list | which ones]"
disable-model-invocation: true
allowed-tools:
  - Bash(agco point *)
  - Bash("/Applications/Agent Companion.app/Contents/Helpers/agco" point *)
---

# Open items of this session

Agent Companion reads the conversation in the background and keeps a short list of what is left to do. The user typed
`/open-items` to have you work through it now. Answer in the language of the conversation, or of the items when there is
none yet.

The list, unchecked items only:

!`agco point --self list || "/Applications/Agent Companion.app/Contents/Helpers/agco" point --self list || true`

The list above is current: no need to fetch it again before starting. If there is no item in it, or an error instead,
take what is left from the conversation and say so.

What the user typed after the command, between the quotes: "$ARGUMENTS"

- Nothing: do the four steps below on the whole list, the work of step 3 included.
- The word `list`: do steps 1 and 2, then stop.
- Anything else: it says which items to handle, or how. Do the four steps on those and leave the others alone.

## 1. Check each item against the present

A model wrote this list from the conversation, some time ago. An item can be done already, dropped, a duplicate, or
overtaken by a later decision. Look at the real state (branch, merge request, pipeline, file, service) rather than at
your memory of it. Check off what turns out to be done or dropped, and say what you saw.

## 2. Sort what remains

- **Now**: you can finish it in this session with what the user has already allowed.
- **Needs the user**: a choice that is theirs, or an action that needs their go: sending a message to someone,
  publishing, merging, touching production or shared systems, deleting, spending. Typing `/open-items` is not that go.
  A go given earlier in the conversation covers only what it was given for.
- **Later**: it waits for a date, a person or a run. Say which one, and what will tell you it is over.

Show the sorting in a few lines, then start on the first group without waiting for an answer.

## 3. Do the first group

- One item at a time, by the instructions of the project and of the user.
- Check an item off as soon as its result is verified, not before: `agco point --self done --id <id>`. An item done in
  part stays open. Run this command alone and written this way: that form is already allowed, another one may be refused. Only if the shell does not find `agco`, put
  `"/Applications/Agent Companion.app/Contents/Helpers/agco"` in its place.
- Stuck on one? Note why and go on with the next.
- The list is rewritten while you work. If a number is not found any more, run `agco point --self list` and look for the
  item by its text: it was reworded, or already checked.
- For an item that needs the user, prepare what can be prepared (the draft, the figures, the diff) without taking the
  step that needs their go.

## 4. Report

Name each item by what it says. The user never sees its number.

- Done: each item with what shows it is done.
- Waiting for the user: questions numbered from 1, each with what you recommend, so that one message can answer them all.
- Later: what each one waits for.

When the user answers, carry on with those items and check them off the same way.
