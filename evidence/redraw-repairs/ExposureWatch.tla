----------------------- MODULE ExposureWatch -----------------------
EXTENDS Integers, FiniteSets
\* Refinement of the post-handoff boundary. A draw below is a successful handoff through
\* the existing presentation-scheduler take. Its slot and transient refusal mechanics are
\* in redraw-early.cfg. A missing notification does not prove the drawable wasn't shown.
\* Each real invalidation grants one additional local exposure. An old notification or
\* cancelled deadline can arrive after a replacement. Ticks are not measurements of AppKit.
CONSTANT Defect
VARIABLES rev, start, visible, owed, active, callbacks, timers, armed, actual, retries, remaining, lost
v == <<rev,start,visible,owed,active,callbacks,timers,armed,actual,retries,remaining,lost>>
Init == /\ rev = 1 /\ start = 1 /\ visible = 0 /\ active = TRUE /\ owed = TRUE
        /\ callbacks = {} /\ timers = {} /\ armed = 0 /\ actual = {} /\ retries = 0 /\ remaining = 2 /\ lost = 0
Change == /\ remaining > 0 /\ remaining' = remaining - 1
          /\ IF active THEN active' \in BOOLEAN ELSE active' = TRUE
          /\ rev' = rev + 1 /\ start' = rev' /\ owed' = TRUE /\ armed' = 0 /\ retries' = 0
          /\ UNCHANGED <<visible,callbacks,timers,actual,lost>>
HandOff == /\ active /\ owed /\ owed' = FALSE
           /\ callbacks' = callbacks \cup {rev}
           /\ armed' = IF retries = 0 \/ Defect = "unbounded" THEN rev ELSE 0
           /\ timers' = IF armed' = 0 THEN timers ELSE timers \cup {rev}
           /\ UNCHANGED <<rev,start,visible,active,actual,retries,remaining,lost>>
Deliver == \E i \in callbacks :
           /\ callbacks' = callbacks \ {i} /\ actual' = actual \cup {i}
           /\ visible' = IF i > visible \/ Defect = "regress" THEN i ELSE visible
           /\ armed' = IF i = armed \/ Defect = "cancelNew" THEN 0 ELSE armed
           /\ UNCHANGED <<rev,start,owed,active,timers,retries,remaining,lost>>
Drop == /\ lost < 2 /\ lost' = lost + 1 /\ \E i \in callbacks : callbacks' = callbacks \ {i}
        /\ UNCHANGED <<rev,start,visible,owed,active,timers,armed,actual,retries,remaining>>
Expire == \E i \in timers :
          /\ timers' = timers \ {i}
          /\ IF i = armed \/ Defect = "stale"
                THEN /\ rev' = rev + 1 /\ owed' = TRUE /\ retries' = retries + 1 /\ armed' = 0
                     /\ visible' = IF Defect = "fabricate" THEN rev ELSE visible
                ELSE UNCHANGED <<rev,owed,retries,armed,visible>>
          /\ UNCHANGED <<start,active,callbacks,actual,remaining,lost>>
Service == HandOff \/ Deliver \/ Expire
Next == Service \/ Change \/ Drop
Spec == Init /\ [][Next]_v /\ WF_v(Service)
Exact == /\ retries \in 0..1 /\ rev = start + retries
         /\ visible \in actual \cup {0} /\ \A i \in actual : visible >= i
         /\ armed # 0 => (active /\ ~owed /\ armed = rev /\ armed \in timers /\ armed > visible)
         /\ active /\ ~owed /\ visible < rev /\ retries = 0 => armed = rev
         /\ ~active => (armed = 0 /\ retries = 0)
         /\ active /\ ~owed /\ callbacks = {} /\ armed = 0 /\ lost <= 1 => visible >= start
Quiesce == <>[](callbacks = {} /\ timers = {} /\ (~active \/ ~owed))
====================================================================
