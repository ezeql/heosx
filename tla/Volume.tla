------------------------------- MODULE Volume -------------------------------
(***************************************************************************)
(* The volume slider (AppModel.setVolume, VolumeSend): every step of a    *)
(* drag asks for a level; one command per speaker is on the wire, and     *)
(* only the newest level waits behind it, replacing any older one.        *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Levels, MaxMoves

None == 1000   \* no level

VARIABLES
    sending,    \* FALSE for .idle, TRUE for .sending(next:)
    next,       \* the level waiting behind the one on the wire, or None
    wire,       \* the level being sent, None when idle
    device,     \* the speaker's level
    asked,      \* the last level asked for
    moves

vars == <<sending, next, wire, device, asked, moves>>

Init ==
    /\ sending = FALSE
    /\ next = None
    /\ wire = None
    /\ device = 0
    /\ asked = 0
    /\ moves = 0

Move(l) ==
    /\ moves < MaxMoves
    /\ moves' = moves + 1
    /\ asked' = l
    /\ IF sending
       THEN /\ next' = l                \* replaces any older one waiting
            /\ UNCHANGED <<sending, wire>>
       ELSE /\ sending' = TRUE
            /\ wire' = l
            /\ UNCHANGED next
    /\ UNCHANGED device

(* The command returns; the newest waiting level goes next. *)
Sent ==
    /\ wire # None
    /\ device' = wire
    /\ IF next # None
       THEN /\ wire' = next
            /\ next' = None
            /\ UNCHANGED sending
       ELSE /\ wire' = None
            /\ sending' = FALSE
            /\ UNCHANGED next
    /\ UNCHANGED <<asked, moves>>

Next == (\E l \in Levels : Move(l)) \/ Sent

Spec == Init /\ [][Next]_vars /\ WF_vars(Sent)

(* Sending means one level on the wire; idle means none and none waiting. *)
OneOnTheWire == sending <=> wire # None
NothingWaitsIdle == ~sending => next = None

(* Once idle, the speaker is where the slider was left. *)
LandsOnTheLast == ~sending => device = asked

(* A drag always comes to rest. *)
ComesToRest == <>[](~sending)
=============================================================================
