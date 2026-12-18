# Back Tap → log an expense

Double-tap the back of your iPhone, enter an amount, say what it was, pick **Personal or household**, and Juno files it in the right category of that list. It works offline: the entry is kept on the phone either way.

## The native way: Log purchase (recommended)

Juno adds a **Log purchase** action to the Shortcuts app. It runs without opening Juno, so there's no Face ID and no switching apps.

1. In **Shortcuts**, tap **+**, search **Juno**, and tap **Log purchase**. Rename the shortcut **Log purchase** and tap **Done**. There's nothing to configure: it always asks.
2. Go to **Settings → Accessibility → Touch → Back Tap → Double Tap** and choose **Log purchase**.
3. Double-tap the back of the phone. It asks **How much?**, **What was it?** and **Personal or household?**, then says "Saved …".

The entry is kept on the phone, and also posted straight to Juno's server inbox when you're signed in to sync, so the laptop has it within minutes without Juno ever opening on the phone. If the post doesn't go through, the dialog adds "It syncs when you next open Juno". Either way the category is picked from what you wrote (see *How Juno picks the category* below). A sentence with no number ("Log by sentence") is kept for you to finish: Juno's Home lists it under **Needs you**. Siri works too: "Log a purchase in Juno".

## The link way (opens Juno)

## 1. Build the Shortcut

In the **Shortcuts** app, tap **+** and name the shortcut **Log expense**. Then add these actions in order:

1. **Ask for Input**: set Input Type to *Number* and Prompt to "Amount". Its result is *Provided Input*.
2. **Ask for Input**: set Input Type to *Text* and Prompt to "What was it?". Type or dictate a few words, like "kalei coffee" or "spinneys".
3. **URL Encode**: encode the text from step 2, so spaces and Arabic survive the link. Its result is *URL Encoded Text*.
4. **List**: add two items, `Personal` and `Household`.
5. **Choose from List**: choose from the list in step 4. Its result is *Chosen Item*.
6. **URL**: enter the text below, inserting the three variables where the brackets are:
   ```text
   juno://add?amount=[Provided Input]&note=[URL Encoded Text]&scope=[Chosen Item]
   ```
7. **Open URLs**.

### How Juno picks the category

From the note, and only among the categories of the scope you picked (a household entry never lands in a personal category):

1. **Your history:** a note you have filed before goes where it went last time, with no AI call. If you correct an entry's category, the next one follows the correction.
2. **The AI, for every new note:** it gets that scope's categories and your own past entries that share words with the note, and must answer with one of those category names. It costs about $0.00013 a note on gpt-5-mini.
3. **Keywords, on the phone, while the AI can't be reached:** common words ("coffee", "fuel", "rent") file the entry at once, offline too. Juno then has the AI take a second look the next time it opens and the AI answers, and the AI's pick replaces the keyword's. Being offline never uses up an entry's tries.

A guess the AI isn't sure of shows as "Outings?" in the toast and in Activity until you open the entry and save it. An entry you've changed by hand is never re-filed. Guesses still waiting for a second look, or that the AI wasn't sure of, don't count as your history until confirmed. Without AI (not signed in and no key of your own), the keyword guess is final.

## 2. Attach it to Back Tap

Go to **Settings → Accessibility → Touch → Back Tap → Double Tap** and choose **Log expense**. You can attach a different shortcut to **Triple Tap**, for example one that adds `&confirm=1` to the link so it opens the add sheet instead of saving straight away.

## Link reference

| Parameter | Meaning |
|---|---|
| `amount` | `12.50`, `12,50`, `$12.50`. If you include it, the entry saves straight away. |
| `category` | Optional. Matched loosely by name: "grocery" and "Groceris" both find Groceries. A spending category belongs to one scope, and the entry takes that scope. Leave it out to have Juno file the entry from the note. |
| `scope` | `personal` or `household` (`other`, from older Shortcuts, means personal). When two scopes each have a category of the name given (Subscriptions), this picks which. Without a category, it is who the entry was for (default personal). |
| `note` | What it was. Without a category, Juno files the entry from this. |
| `account` | Matched by name. If you leave it out, the first account is used. |
| `type` | `expense` or `income`. If you leave it out, the category decides, so "Salary" means income. |
| `date` | `2026-10-01` or `yesterday`. If you leave it out, today is used. |
| `confirm=1` | Opens the add sheet prefilled instead of saving. |

A link with no amount opens the add sheet. You can test links on any platform in **Settings → Back Tap → Try a link**.
