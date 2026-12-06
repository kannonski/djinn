# djinn's domain

The words djinn uses on screen and in code. The code name follows when it differs.

## Music

- **Track**: a piece of music in the library, with what djinn found in it ahead of time: beats, bars, sections, key, styles.
- **Bar** and **bar 1**: bars are counted from bar 1. When djinn gets bar 1 wrong, the DJ moves it with the beat counter (`bar_one`, `bar_shift`).
- **Phrase**: 8 bars counted from bar 1.
- **Section**: a stretch of a track that starts on a bar, such as an intro, a drop or a breakdown. Its name is shown only when djinn is sure of it. The DJ can rename, merge or split them; theirs are kept with the track.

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
- **Level match**: in an armed mix, B's trim is set to A's loudness and stays there. B's lows, mids and highs follow A's tone while A can still be heard, then come back to B's own sound as A fades out. A blend also keeps the mids and highs level where both decks play at full. There is no level match on the Rane, which mixes in hardware. Settings → Audio → Armed mixes turns it off (`level_match`).
