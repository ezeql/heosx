------------------------------ MODULE Playing ------------------------------
(***************************************************************************)
(* Clicks to play, overlapping (AppModel.play): a link first resolves,    *)
(* which takes seconds, then may start an ffmpeg conversion served from   *)
(* this Mac, then sends play_stream; anything from a HEOS source (a track, *)
(* an album, a favorite) sends its command at once. Commands reach the    *)
(* speaker in order, behind the client's gate, and their answers come back *)
(* in that order; each may fail.                                          *)
(*                                                                         *)
(* The two flags are the fixes this model found; set either to FALSE to    *)
(* see the bug it closes:                                                  *)
(*   Latest  a link still resolving gives up when anything was clicked     *)
(*           after it, so the last click is what plays.                    *)
(*   Settle  a conversion is only stopped once something newer plays; one  *)
(*           whose own play fails is stopped. Before, starting a click     *)
(*           stopped what was playing, even when that click then failed.   *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Clicks,   \* 1..N, in the order they are made
          Latest,   \* fix: the latest click wins
          Settle    \* fix: stop conversions only once something newer plays

VARIABLES
    pc,           \* each click's step
    kind,         \* "link" or "entry" (a HEOS source)
    hls,          \* a link that needs converting here
    result,       \* "none" | "ok" | "fail"
    latest,       \* the last click made, 0 before any
    conversions,  \* clicks whose conversion is running here
    wire,         \* commands on their way to the speaker, in order
    answers,      \* their answers on their way back, in order
    speaker,      \* the click the speaker plays, 0 for what it played before
    own           \* the link the app shows as its own stream, 0 for none

vars == <<pc, kind, hls, result, latest, conversions, wire, answers, speaker, own>>

Init ==
    /\ pc = [c \in Clicks |-> "idle"]
    /\ kind = [c \in Clicks |-> "entry"]
    /\ hls = [c \in Clicks |-> FALSE]
    /\ result = [c \in Clicks |-> "none"]
    /\ latest = 0
    /\ conversions = {}
    /\ wire = <<>>
    /\ answers = <<>>
    /\ speaker = 0
    /\ own = 0

(* A click, in order. A link starts resolving; a HEOS source is sent at once. *)
Click(c, k) ==
    /\ pc[c] = "idle"
    /\ \A d \in Clicks : d < c => pc[d] # "idle"
    /\ latest' = c
    /\ kind' = [kind EXCEPT ![c] = k]
    /\ IF k = "link"
       THEN /\ pc' = [pc EXCEPT ![c] = "resolving"]
            /\ UNCHANGED wire
       ELSE /\ pc' = [pc EXCEPT ![c] = "sent"]
            /\ wire' = Append(wire, c)
    /\ UNCHANGED <<hls, result, conversions, answers, speaker, own>>

(* The link is resolved: converted here or played directly. *)
Resolved(c, h) ==
    /\ pc[c] = "resolving"
    /\ hls' = [hls EXCEPT ![c] = h]
    /\ IF Latest /\ latest # c
       THEN /\ pc' = [pc EXCEPT ![c] = "done"]          \* superseded: nothing started
            /\ UNCHANGED <<conversions, wire>>
       ELSE /\ pc' = [pc EXCEPT ![c] = "sent"]
            /\ wire' = Append(wire, c)
            /\ conversions' =
                 IF Settle THEN (IF h THEN conversions \cup {c} ELSE conversions)
                 ELSE (IF h THEN {c} ELSE {})            \* begin() or stop() replaced it
    /\ UNCHANGED <<kind, result, latest, answers, speaker, own>>

(* The speaker takes the oldest command, or refuses it. *)
Speaker(ok) ==
    /\ wire # <<>>
    /\ wire' = Tail(wire)
    /\ answers' = Append(answers, <<Head(wire), ok>>)
    /\ speaker' = IF ok THEN Head(wire) ELSE speaker
    /\ UNCHANGED <<pc, kind, hls, result, latest, conversions, own>>

(* The app hears back. *)
Answered ==
    /\ answers # <<>>
    /\ LET c == Head(answers)[1]
           ok == Head(answers)[2]
       IN /\ answers' = Tail(answers)
          /\ pc' = [pc EXCEPT ![c] = "done"]
          /\ result' = [result EXCEPT ![c] = IF ok THEN "ok" ELSE "fail"]
          /\ own' = IF ~ok THEN own ELSE IF kind[c] = "link" THEN c ELSE 0
          /\ conversions' =
               IF Settle
               THEN IF ok THEN {d \in conversions : d >= c}   \* older ones are over
                    ELSE conversions \ {c}                    \* its own is no use
               ELSE IF ok /\ kind[c] = "entry" THEN {} ELSE conversions
    /\ UNCHANGED <<kind, hls, latest, wire, speaker>>

Next ==
    \/ \E c \in Clicks, k \in {"link", "entry"} : Click(c, k)
    \/ \E c \in Clicks, h \in BOOLEAN : Resolved(c, h)
    \/ \E ok \in BOOLEAN : Speaker(ok)
    \/ Answered

Spec == Init /\ [][Next]_vars

(* --- what must hold once every click has been dealt with ---------------- *)

Quiet == wire = <<>> /\ answers = <<>> /\ \A c \in Clicks : pc[c] \in {"idle", "done"}

Playing(c) == c # 0 /\ kind[c] = "link"

(* The screen shows the link that plays, or none when a HEOS source plays. *)
ScreenMatches == Quiet => own = IF Playing(speaker) THEN speaker ELSE 0

(* A converted link that plays still has its conversion. *)
StreamAlive == Quiet => (Playing(speaker) /\ hls[speaker] => speaker \in conversions)

(* No ffmpeg runs for something that does not play. *)
NoIdleConversion == Quiet => conversions \subseteq {speaker}

(* When the last click played, it is what plays. *)
LastClickWins == Quiet /\ latest # 0 /\ result[latest] = "ok" => speaker = latest
=============================================================================
