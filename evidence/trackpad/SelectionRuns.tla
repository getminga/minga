---------------------------- MODULE SelectionRuns ----------------------------
EXTENDS Integers, Sequences, TLC
CONSTANT Defect
VARIABLES inputs, received, hidden, target, closed
vars == <<inputs, received, hidden, target, closed>>
Limit == 6
RECURSIVE Sum(_,_,_)
Sum(s,n,visibleOnly) == IF n = 0 THEN 0 ELSE Sum(s,n-1,visibleOnly) + (IF visibleOnly /\ s[n].held THEN 0 ELSE s[n].delta)
Anchor == Sum(inputs, received, FALSE)
Outstanding(idx) == IF idx <= received THEN 0 ELSE Sum(inputs,idx,FALSE) - Anchor
RECURSIVE Discount(_)
Discount(r) == IF r = 0 THEN 0 ELSE Discount(r-1) + Outstanding(hidden[r].last) - Outstanding(hidden[r].first-1)
Expected == Anchor + Sum(inputs,Len(inputs),TRUE) - Sum(inputs,received,TRUE)
Visible == target - Discount(Len(hidden))
Exact == Visible = Expected /\ target = Sum(inputs, Len(inputs), FALSE) /\ Len(hidden) <= Len(inputs)-received /\ (received = Len(inputs) => hidden = <<>>)
Init == /\ inputs = <<>> /\ received = 0 /\ hidden = <<>> /\ target = 0 /\ closed = FALSE
Add(d,hold) == LET i == Len(inputs)+1
                   k == Len(hidden)
               IN /\ ~closed /\ i <= Limit
                  /\ inputs' = Append(inputs,[delta |-> d, held |-> hold])
                  /\ target' = (IF Defect = "stale" /\ hold THEN Anchor ELSE target) + d
                  /\ hidden' = IF ~hold THEN (IF Defect = "reveal" THEN <<>> ELSE hidden)
                               ELSE IF k > 0 /\ (hidden[k].last = i-1 \/ Defect = "bridge")
                                    THEN [hidden EXCEPT ![k].last = i]
                                    ELSE Append(hidden,[first |-> i,last |-> i])
                  /\ UNCHANGED <<received,closed>>
Ack(n) == /\ n > received /\ n <= Len(inputs)
          /\ received' = n
          /\ hidden' = SelectSeq(hidden,LAMBDA run : (IF Defect = "early" THEN run.first ELSE run.last) > n)
          /\ UNCHANGED <<inputs,closed,target>>
End == /\ ~closed /\ closed' = TRUE /\ UNCHANGED <<inputs,received,hidden,target>>
Deliver == \E n \in 1..Len(inputs) : Ack(n)
Next == (\E d \in {-1,1}, h \in BOOLEAN : Add(d,h)) \/ Deliver \/ End
Spec == Init /\ [][Next]_vars /\ WF_vars(End) /\ WF_vars(Deliver)
Drain == <>[](closed /\ received = Len(inputs) /\ hidden = <<>> /\ Visible = Anchor)
=============================================================================
