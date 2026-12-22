-------------------------- MODULE PointRest --------------------------
EXTENDS Integers, Sequences, TLC
\* Local refinement of the whole-row frontier in specs/scroll, not a replacement for that proof.
\* One resident pane; inputs already fenced by attachment/epoch. Acknowledgements cover prefixes.
\* Each unit is a quarter row. The top and bottom are whole rows. Clipping rejects excess input;
\* elastic feedback outside the content is not a new anchor or a saved remainder.
CONSTANT Defect
VARIABLES anchor, intents, fraction, ideal, lift, count, phase, moved
v == <<anchor, intents, fraction, ideal, lift, count, phase, moved>>
Height == 4
Limit == 3
Clamp(x,b) == IF x < 0 THEN 0 ELSE IF x > b THEN b ELSE x
Top == IF intents = <<>> THEN anchor ELSE intents[Len(intents)]
Shown == Top * Height + fraction
Init == /\ anchor \in 0..Limit /\ intents = <<>> /\ fraction = 0 /\ ideal = anchor * Height
        /\ lift = ideal /\ count = 0 /\ phase = "rest" /\ moved = FALSE
\* A touch or event following release inherits the saved sub-row position. A momentum tail
\* follows an ended gesture with no promise about intervening acknowledgements.
Begin == /\ phase = "rest" /\ count < 4 /\ phase' \in {"finger", "momentum"}
         /\ fraction' = IF Defect = "touch" THEN 0 ELSE fraction
         /\ UNCHANGED <<anchor,intents,ideal,lift,count,moved>>
Delta == /\ phase # "rest" /\ count < 4
         /\ \E d \in {-7,-4,-3,-1,1,3,4,7} :
            LET sub == fraction + d
                goal == Clamp(Top + (sub \div Height), Limit)
                clipped == Top * Height + sub \notin 0..(Height*Limit)
            IN /\ intents' = IF goal = Top THEN intents ELSE Append(intents, goal)
               /\ fraction' = IF clipped THEN 0 ELSE sub % Height
               /\ ideal' = Clamp(ideal + d, Height*Limit)
         /\ count' = count + 1 /\ moved' = TRUE
         /\ UNCHANGED <<anchor,lift,phase>>
Release == /\ phase # "rest" /\ phase' = "rest" /\ lift' = Shown
           /\ fraction' = IF Defect = "release" THEN 0 ELSE fraction
           /\ UNCHANGED <<anchor,intents,ideal,count,moved>>
Ack == /\ intents # <<>>
       /\ \E i \in 1..Len(intents) :
          /\ anchor' = intents[i] /\ intents' = SubSeq(intents, i+1, Len(intents))
          /\ fraction' = CASE Defect = "ack" -> 0 [] Defect = "twice" -> fraction + (anchor'-anchor)*Height [] OTHER -> fraction
       /\ UNCHANGED <<ideal,lift,count,phase,moved>>
Reset == /\ count < 4 /\ moved /\ anchor' \in 0..Limit /\ intents' = <<>>
         /\ fraction' = IF Defect = "carry" THEN fraction ELSE 0
         /\ ideal' = anchor' * Height /\ lift' = ideal' /\ count' = count+1 /\ phase' = "rest" /\ moved' = FALSE
Next == Begin \/ Delta \/ Release \/ Ack \/ Reset
Spec == Init /\ [][Next]_v /\ WF_v(Ack)
Exact == /\ Shown = ideal /\ fraction \in 0..(Height-1) /\ Shown \in 0..(Limit*Height)
         /\ phase = "rest" => Shown = lift
Drain == <>([](intents = <<>>))
======================================================================
