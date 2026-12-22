------------------------------- MODULE ClampMotion -------------------------------
EXTENDS Integers, TLC
CONSTANT Defect
VARIABLES shift, low, high, count, expected, closed
vars == <<shift, low, high, count, expected, closed>>
Limit == 8
Bound(x) == IF x < 0 THEN 0 ELSE IF x > Limit THEN Limit ELSE x
Replay(x) == IF x + shift < low THEN low ELSE IF x + shift > high THEN high ELSE x + shift
Exact == /\ 0 <= low /\ low <= high /\ high <= Limit
         /\ \A x \in 0..Limit : Replay(x) = expected[x]
Init == /\ shift = 0 /\ low = 0 /\ high = Limit /\ count = 0 /\ closed = FALSE
        /\ expected = [i \in 0..Limit |-> i]
Move(d) == /\ ~closed /\ count < 7
           /\ shift' = IF Defect = "replace" THEN d ELSE shift+d
           /\ low' = IF Defect = "lower" THEN 0 ELSE Bound(low+d)
           /\ high' = IF Defect = "upper" THEN Limit ELSE Bound(high+d)
           /\ expected' = [i \in 0..Limit |-> Bound(expected[i]+d)]
           /\ count' = count+1 /\ UNCHANGED closed
Finish == /\ ~closed /\ closed' = TRUE /\ UNCHANGED <<count, shift, low, high, expected>>
Next == Finish \/ (\E d \in {-9,-4,-3,-1,1,3,4,9} : Move(d))
Spec == Init /\ [][Next]_vars /\ WF_vars(Finish)
Rest == <>[](closed /\ Exact)
==================================================================================
