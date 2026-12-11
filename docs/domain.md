# seyir's domain

The words seyir uses on screen and in code. The code name follows when it differs.

## Music

- **Track**: a piece of music in the library, with what seyir found in it ahead of time: beats, bars, sections, key, styles.
- **Bar** and **bar 1**: bars are counted from bar 1. When seyir gets bar 1 wrong, the DJ moves it with the beat counter (`bar_one`, `bar_shift`).
- **Phrase**: 8 bars counted from bar 1.
- **Section**: a stretch of a track that starts on a bar, such as an intro, a drop or a breakdown. Its name is shown only when seyir is sure of it. The DJ can rename, merge or split them; theirs are kept with the track.

## Library

- **Library**: the DJ's music and their work on it, whichever sources its tracks come from.
- **Source**: where tracks come from. It is either a **folder**, on this computer or a drive such as the T7, or a **server**, such as villaelwy. Sources are added in Settings → Library. Each source has its own line under Library in the tree, and a tap on it shows only its tracks. A source can be hidden: its tracks then leave the list, search, picks and the journey.
- **Home**: the folder that holds the library's `.seyir`. It keeps the analysis of the folders, a copy of each server's analysis, the DJ's work, and the tracks downloaded from servers. The DJ's work is hot cues, bar 1, the sections they changed, gigs, crates and history. It includes their work on a server's tracks, so seyir only ever reads from a server.
- **Local** and **stream**: a track in a folder is local, and a track on a server is stream, marked ☁. A track that is in both, with the same audio, shows once and plays from the folder.
- **Stream**: a stream track loads while its server answers. It comes in whole, then plays like a local track. If the server does not allow downloads, the track is held in memory only.
- **Download**: only where the server allows it. Tracks that were played stay on this computer for a while (the cache). **Download** on a gig or crate copies its stream tracks into the home ahead, for good. They then play without the server and travel to gigs with the home, like Serato's Offline Locker. Downloaded tracks are marked ☁✓, and the gig or crate counts those that play without a server until all do. **Remove download** lets them go, unless another gig or crate downloads them.
- **Offline**: a server that does not answer. Its tracks stay listed with their analysis, but those that are neither downloaded nor in the cache are greyed out and do not load.
- **Who analyses what**: a server analyses its own tracks, and seyir analyses the tracks in folders. Neither one redoes the other's work.

## Decks

- **Deck**: A or B. Each plays one track.
- **Load**: puts a track on a deck. Track B is cued at B's section.
- **Jump**: moves a deck to a section. A playing deck goes to the section's start at once, as a hot cue does. A stopped deck is cued there.
- **Unload**: empties a deck that is not playing.
- **Hot cue**: one of a deck's eight points the DJ sets on the track. A pad plays from it, or sets it at the playhead when empty.
- **Pads**: what a deck's eight pads play, on the page and the Rane alike: its hot cues (CUES, the Rane's HOT CUE), its sections (SECTIONS, the Rane's SAVED LOOP), or its stems (STEMS). The sections are also drawn along the track, over its overview.
- **Kept stems**: a gig's or crate's tracks with their stems split ahead ("Separate stems"), kept with the library so a deck has them at once.

## Mixing

To **mix** is to go from track A, which is playing, to track B.

A **plan** says what gets mixed and how (`plan` in the engine and on the WebSocket). It has four parts:

- **A's section**: where in A the mix starts (`at`, a bar of A).
- **Track B**: what comes in.
- **B's section**: where in B it comes in (`entry`, a bar of B).
- **Transition**: the technique, which is cut, blend, echo out, stem swap or one of the DJ's own, plus its length in bars (`kind`, `beats`).

There is one view, **Live**, in three layouts (Lanes, Mix ⇄ Dig, Side library). A plan is made in the transition bar. B's section is the bar B is cued on (its pads), or a pick's.

- **Band**: the mix drawn under a deck's sections. On A, it runs from A's section for the transition's length. On B, it runs from B's section. Dragging a band snaps it to section starts and every 8 bars. Dragging A's band moves A's section; dragging B's band cues B there.
- **Own transition**: a transition made in Settings → Transitions (`kind` custom, `transition` its id). It has a name, a length in bars, and EQ or stems. Each control of each deck (gain, then low/mid/high or drums/bass/vocals/rest) ramps once, from one level to another between two bars; a ramp whose ends meet swaps over a beat. Each deck can also play one effect over a stretch, at an amount. The four built in can be duplicated as a start. A shorter or longer length in the transition bar stretches it. With stems and no stems in, it blends instead, as a stem swap does.

- **Picks**: tracks suggested to follow the one playing, either because they sound like it or because they follow the journey. With picks shown with their sections, a tap on a pick's section strip chooses track B and B's section.
- **Journey**: where the DJ wants the night to go next (Hold, Lift, Peak, Ease, Switch), steering the picks.
- **Arm**: hands the plan to the engine, which loads B if it has to and starts the mix by itself at A's section.
- **Now**: starts the mix on the next bar.
- **× (cancel)**: drops a plan that is armed or running.
- **Running**: the engine is mixing. Touching a control it moves takes that control over, and the rest carries on.
- **Level match**: a track loaded is trimmed to the deck playing, or with nothing playing to −10 LUFS (club masters come down; a quieter track goes up only as far as its peaks allow). In an armed mix, B's trim is set to A's loudness and stays there. B's lows, mids and highs follow A's tone while A can still be heard, then come back to B's own sound as A fades out. A blend also keeps the mids and highs level where both decks play at full. There is no level match on the Rane, which mixes in hardware. Settings → Audio → Levels turns it off (`level_match`).
- **Levels light** (phone): red when the master clips (the mix before its soft clip over full scale in the last 3 s), with a button that lowers the master by as much; amber with levels as they are when the next track is more than 1.5 dB off the one playing, with Match; else green, with what the engine trimmed the next track by.
