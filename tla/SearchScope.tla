---------------------------- MODULE SearchScope ----------------------------
(***************************************************************************)
(* Where a search goes (AppModel.chooseSearch): a service, and one of the *)
(* kinds of search it offers, which are asked of the speaker the first    *)
(* time that service is chosen. Choosing again, or the sources reloading, *)
(* can happen while that question is out. The user can also pick another  *)
(* kind among those the chosen service offers.                            *)
(*                                                                         *)
(* Explicit is the fix this model found: the scope is loading until the   *)
(* service's kinds are known, nothing searches meanwhile, and an answer   *)
(* for a service no longer chosen changes nothing. Set it to FALSE to see  *)
(* the code before: a search ran with the last service's kind, and a late *)
(* answer could set a kind the chosen service does not offer.             *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS MaxChoices, Explicit

Services == {"tidal", "deezer"}
\* As the speaker answers browse/get_search_criteria.
Offered == ("tidal" :> {1, 2, 3, 6}) @@ ("deezer" :> {1, 2, 3})
Default == 3   \* Track, which most services offer

VARIABLES
    source,     \* the chosen service
    criterion,  \* the chosen kind of search
    loading,    \* Explicit: the kinds of the chosen service are not known yet
    known,      \* services whose kinds the app has
    asking,     \* questions out: [service, kept, n]
    choices     \* choices made

vars == <<source, criterion, loading, known, asking, choices>>

(* The kind kept from before when the service offers it, else Track, else any. *)
Pick(s, kept) ==
    IF kept \in Offered[s] THEN kept
    ELSE IF Default \in Offered[s] THEN Default
    ELSE CHOOSE k \in Offered[s] : TRUE

Init ==
    /\ source = "tidal"
    /\ criterion = Default
    /\ loading = Explicit
    /\ known = {}
    /\ asking = {[service |-> "tidal", kept |-> Default, n |-> 0]}
    /\ choices = 0

Choose(s) ==
    /\ choices < MaxChoices
    /\ choices' = choices + 1
    /\ source' = s
    /\ LET kept == criterion IN
       IF s \in known
       THEN /\ criterion' = Pick(s, kept)
            /\ loading' = FALSE
            /\ UNCHANGED asking
       ELSE /\ asking' = asking \cup {[service |-> s, kept |-> kept, n |-> choices + 1]}
            /\ loading' = Explicit
            /\ UNCHANGED criterion
    /\ UNCHANGED known

Answer(q) ==
    /\ q \in asking
    /\ asking' = asking \ {q}
    /\ known' = known \cup {q.service}
    /\ IF Explicit
       THEN IF loading /\ source = q.service
            THEN /\ criterion' = Pick(q.service, q.kept)
                 /\ loading' = FALSE
            ELSE UNCHANGED <<criterion, loading>>
       ELSE /\ criterion' = Pick(q.service, q.kept)   \* whatever is chosen by now
            /\ UNCHANGED loading
    /\ UNCHANGED <<source, choices>>

(* The segmented control lists the chosen service's kinds once known. *)
PickKind(k) ==
    /\ ~loading
    /\ source \in known
    /\ k \in Offered[source]
    /\ criterion' = k
    /\ UNCHANGED <<source, loading, known, asking, choices>>

Next ==
    \/ \E s \in Services : Choose(s)
    \/ \E q \in asking : Answer(q)
    \/ \E k \in UNION {Offered[s] : s \in Services} : PickKind(k)

Spec == Init /\ [][Next]_vars

(* A search only goes out with a kind the chosen service offers. *)
SearchesFit == ~loading => criterion \in Offered[source]
=============================================================================
