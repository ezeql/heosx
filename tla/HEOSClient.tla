----------------------------- MODULE HEOSClient -----------------------------
(***************************************************************************)
(* The HEOS client of HEOS.swift: one TCP connection, one command on the   *)
(* wire at a time behind a gate, replies recognized by name (the protocol  *)
(* has no sequence ids), reconnecting with backoff after a drop, revive    *)
(* to skip the backoff, and close for good.                                *)
(*                                                                         *)
(* Every command here has the same name and ids, the worst case for        *)
(* matching: a reply is taken by whichever command is pending.             *)
(*                                                                         *)
(* The two flags are the fixes this model found; set either to FALSE to    *)
(* see the bug it closes:                                                  *)
(*   Connecting    connect() marks the link connecting while it waits for  *)
(*                 the socket, so a second call cannot open another one.   *)
(*   DropOnTimeout a command that times out drops the connection, so its   *)
(*                 late reply can never answer the next command.           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Cmds,          \* the commands callers send, e.g. 1..3
          MaxSockets,    \* sockets the model may open
          MaxConnects,   \* connect() calls
          MaxGens,       \* reconnect loops the environment may cause
          Connecting,    \* fix: the connecting state
          DropOnTimeout  \* fix: a timeout drops the connection

Sockets == 1..MaxSockets
NoCmd == 0

VARIABLES
    link,      \* "idle" | "connecting" | "open" | "retrying" | "closed"
    sock,      \* the socket attached while open, 0 otherwise
    gen,       \* the current reconnect loop; a new one cancels the last
    attempts,  \* loops whose Net.open is in flight (cancelled ones included)
    opening,   \* connect() calls waiting for their Net.open
    connects,  \* connect() calls made
    opened,    \* sockets made so far
    live,      \* sockets opened and not cancelled
    holder,    \* the command holding the gate, NoCmd when free
    queue,     \* commands waiting for the gate, first in line first
    pending,   \* the command waiting for its reply, NoCmd when none
    st,        \* each command's step
    answered,  \* for each command, whose reply it got (NoCmd: none)
    wire       \* per socket, the commands the device has yet to answer

vars == <<link, sock, gen, attempts, opening, connects, opened, live,
          holder, queue, pending, st, answered, wire>>

Steps == {"new", "queued", "go", "sent", "replied", "failed", "done"}

TypeOK ==
    /\ link \in {"idle", "connecting", "open", "retrying", "closed"}
    /\ sock \in Sockets \cup {0}
    /\ attempts \subseteq Nat
    /\ live \subseteq Sockets
    /\ holder \in Cmds \cup {NoCmd}
    /\ pending \in Cmds \cup {NoCmd}
    /\ st \in [Cmds -> Steps]
    /\ answered \in [Cmds -> Cmds \cup {NoCmd}]
    /\ wire \in [Sockets -> Seq(Cmds)]

Init ==
    /\ link = "idle"
    /\ sock = 0
    /\ gen = 0
    /\ attempts = {}
    /\ opening = 0
    /\ connects = 0
    /\ opened = 0
    /\ live = {}
    /\ holder = NoCmd
    /\ queue = <<>>
    /\ pending = NoCmd
    /\ st = [c \in Cmds |-> "new"]
    /\ answered = [c \in Cmds |-> NoCmd]
    /\ wire = [s \in Sockets |-> <<>>]

(* fail(pending): the waiting command throws. *)
FailPending ==
    /\ pending' = NoCmd
    /\ st' = IF pending = NoCmd THEN st ELSE [st EXCEPT ![pending] = "failed"]

(* attach(): a fresh socket becomes the link, unless closed meanwhile. *)
Attach(s) ==
    IF link = "closed"
    THEN UNCHANGED <<link, sock, live>>
    ELSE /\ link' = "open"
         /\ sock' = s
         /\ live' = live \cup {s}

(* drop(): the attached socket is gone; a new reconnect loop starts. *)
Drop ==
    /\ link' = "retrying"
    /\ sock' = 0
    /\ live' = live \ {sock}
    /\ gen' = gen + 1
    /\ FailPending

(* --- connect() and close() ------------------------------------------- *)

Connect ==
    /\ connects < MaxConnects
    /\ connects' = connects + 1
    /\ IF link = "idle"
       THEN /\ opening' = opening + 1
            /\ link' = IF Connecting THEN "connecting" ELSE "idle"
       ELSE UNCHANGED <<opening, link>>
    /\ UNCHANGED <<sock, gen, attempts, opened, live, holder, queue,
                   pending, st, answered, wire>>

ConnectOpened ==
    /\ opening > 0
    /\ opened < MaxSockets
    /\ opening' = opening - 1
    /\ opened' = opened + 1
    /\ Attach(opened + 1)
    /\ UNCHANGED <<gen, attempts, connects, holder, queue, pending, st,
                   answered, wire>>

ConnectFailed ==
    /\ opening > 0
    /\ opening' = opening - 1
    /\ link' = IF link = "connecting" THEN "idle" ELSE link
    /\ UNCHANGED <<sock, gen, attempts, connects, opened, live, holder,
                   queue, pending, st, answered, wire>>

Close ==
    /\ link # "closed"
    /\ link' = "closed"
    /\ sock' = 0
    /\ live' = live \ {sock}
    /\ FailPending
    /\ UNCHANGED <<gen, attempts, opening, connects, opened, holder, queue,
                   answered, wire>>

(* --- the reconnect loop and revive() --------------------------------- *)

(* The current loop wakes and calls Net.open. *)
RetryOpen ==
    /\ link = "retrying"
    /\ gen \notin attempts
    /\ attempts' = attempts \cup {gen}
    /\ UNCHANGED <<link, sock, gen, opening, connects, opened, live, holder,
                   queue, pending, st, answered, wire>>

(* Net.open answers loop g: attached only if g is still the live loop. *)
RetryOpened(g) ==
    /\ g \in attempts
    /\ opened < MaxSockets
    /\ attempts' = attempts \ {g}
    /\ opened' = opened + 1
    /\ IF g = gen /\ link = "retrying"
       THEN Attach(opened + 1)
       ELSE UNCHANGED <<link, sock, live>>   \* cancelled: the socket is closed at once
    /\ UNCHANGED <<gen, opening, connects, holder, queue, pending, st,
                   answered, wire>>

RetryFailed(g) ==
    /\ g \in attempts
    /\ attempts' = attempts \ {g}
    /\ UNCHANGED <<link, sock, gen, opening, connects, opened, live, holder,
                   queue, pending, st, answered, wire>>

(* revive() while retrying: the loop starts over at once. *)
Revive ==
    /\ link = "retrying"
    /\ gen < MaxGens
    /\ gen' = gen + 1
    /\ UNCHANGED <<link, sock, attempts, opening, connects, opened, live,
                   holder, queue, pending, st, answered, wire>>

(* The socket fails under the app (stateUpdateHandler, or the device hung up). *)
SocketFails ==
    /\ link = "open"
    /\ gen < MaxGens
    /\ Drop
    /\ UNCHANGED <<attempts, opening, connects, opened, holder, queue,
                   answered, wire>>

(* --- command() --------------------------------------------------------- *)

(* acquire(): the gate, or a place in line. *)
Call(c) ==
    /\ st[c] = "new"
    /\ IF holder = NoCmd
       THEN /\ holder' = c
            /\ st' = [st EXCEPT ![c] = "go"]
            /\ UNCHANGED queue
       ELSE /\ queue' = Append(queue, c)
            /\ st' = [st EXCEPT ![c] = "queued"]
            /\ UNCHANGED holder
    /\ UNCHANGED <<link, sock, gen, attempts, opening, connects, opened, live,
                   pending, answered, wire>>

(* Holding the gate: sent on the open socket, or not connected. *)
Send(c) ==
    /\ st[c] = "go"
    /\ IF link = "open"
       THEN /\ pending' = c
            /\ wire' = [wire EXCEPT ![sock] = Append(@, c)]
            /\ st' = [st EXCEPT ![c] = "sent"]
       ELSE /\ st' = [st EXCEPT ![c] = "failed"]
            /\ UNCHANGED <<pending, wire>>
    /\ UNCHANGED <<link, sock, gen, attempts, opening, connects, opened, live,
                   holder, queue, answered>>

(* The device answers the oldest command on socket s. Only the attached
   socket is read; a reply goes to whichever command is pending. *)
Reply(s) ==
    /\ wire[s] # <<>>
    /\ wire' = [wire EXCEPT ![s] = Tail(@)]
    /\ IF s = sock /\ link = "open" /\ pending # NoCmd
       THEN /\ answered' = [answered EXCEPT ![pending] = Head(wire[s])]
            /\ st' = [st EXCEPT ![pending] = "replied"]
            /\ pending' = NoCmd
       ELSE UNCHANGED <<answered, st, pending>>
    /\ UNCHANGED <<link, sock, gen, attempts, opening, connects, opened, live,
                   holder, queue>>

(* No reply in time. *)
Timeout(c) ==
    /\ pending = c
    /\ IF DropOnTimeout
       THEN /\ Drop
       ELSE /\ FailPending
            /\ UNCHANGED <<link, sock, live, gen>>
    /\ UNCHANGED <<attempts, opening, connects, opened, holder, queue,
                   answered, wire>>

(* release(), deferred: the gate goes straight to the next in line. *)
Finish(c) ==
    /\ st[c] \in {"replied", "failed"}
    /\ IF queue = <<>>
       THEN /\ holder' = NoCmd
            /\ st' = [st EXCEPT ![c] = "done"]
            /\ UNCHANGED queue
       ELSE /\ holder' = Head(queue)
            /\ queue' = Tail(queue)
            /\ st' = [st EXCEPT ![c] = "done", ![Head(queue)] = "go"]
    /\ UNCHANGED <<link, sock, gen, attempts, opening, connects, opened, live,
                   pending, answered, wire>>

Next ==
    \/ Connect \/ ConnectOpened \/ ConnectFailed \/ Close
    \/ RetryOpen \/ Revive \/ SocketFails
    \/ \E g \in attempts : RetryOpened(g) \/ RetryFailed(g)
    \/ \E c \in Cmds : Call(c) \/ Send(c) \/ Timeout(c) \/ Finish(c)
    \/ \E s \in Sockets : Reply(s)

Fairness ==
    /\ \A c \in Cmds : WF_vars(Send(c)) /\ WF_vars(Finish(c)) /\ WF_vars(Timeout(c))

Spec == Init /\ [][Next]_vars /\ Fairness

(* --- what must hold ---------------------------------------------------- *)

(* No socket is left open behind the link's back. *)
NoLeakedSocket == live \subseteq {sock}

(* A command gets its own reply, never an earlier command's. *)
RepliesMatch == \A c \in Cmds : answered[c] \in {NoCmd, c}

(* Only the gate's holder is ever on the wire. *)
OneOnTheWire == pending # NoCmd => holder = pending

(* Closed means nothing open and nobody waiting on the wire. *)
ClosedIsClean == link = "closed" => live = {} /\ pending = NoCmd

(* Closed is for good. *)
ClosedStays == [][link = "closed" => link' = "closed"]_vars

(* Every command that was called comes back, answered or failed. *)
CommandsReturn == \A c \in Cmds : st[c] # "new" ~> st[c] = "done"
=============================================================================
