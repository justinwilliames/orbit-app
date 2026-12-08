---
name: stripo-library-cleanup
description: >
  Use this skill whenever the user wants to CLEAN UP, TIDY, DEDUPE, or REORGANISE
  their Stripo email library / workspace — as opposed to building or composing a new
  email (that is stripo-email-builder). The job is housekeeping: find duplicate
  templates and keep only the latest of each, delete stale versions, and file loose
  root-level emails into the correct (often nested) folders. Trigger on "clean up
  Stripo", "clean up my Stripo folders", "tidy the Stripo library", "tidy my Stripo
  workspace", "organise Stripo", "sort my Stripo emails into folders", "keep only the
  latest of each template", "dedupe Stripo", "delete the old Stripo templates",
  "Stripo library cleanup", "my Stripo workspace is a mess", "file these loose emails".
  It plans first, confirms before any permanent delete, then verifies. Do NOT use it to
  write, compose, push or export emails; load stripo-email-builder for that.
---

# Stripo Library Cleanup

Tidy a Stripo workspace: keep the right version of each email, remove stale copies and
file the rest.

## 1. Inventory

Read the folder tree with `orbit_list_stripo_folders` and the emails with
`orbit_list_stripo_emails`. Use `orbit_get_stripo_email` when the home folder or the
last update of one email matters. Folders can nest, so read subfolders too.

## 2. Plan and confirm

Group emails by name. Propose which version to keep, which to delete, which to move and
any new folder. Show the user that plan and get a clear yes before deleting anything.
Exported ESP templates are separate copies, but check with the user before removing
the source of a live program.

## 3. Delete

Call `orbit_delete_stripo_email` with the confirmed IDs only. Never include the master
template. Reload the workspace and read the list again, because the page can show
cards and counts from before the delete.

## 4. File

Stripo has no public folder-write API, so moves happen in the interface:

1. Search by name and restrict the results to the source folder.
2. Select the results and check the selected count.
3. Choose Move to and pick the destination.
4. Leave "Move with modules used in the template" unticked unless the user wants the
   shared modules moved too.

Open folders from their menu; a double-click starts a rename. Identify toolbar icons
by label before clicking, and undo an accidental duplicate straight away.

## 5. Verify

Read the list and folder tree again and compare them with the plan. Report what was
deleted, what moved and anything left over.
