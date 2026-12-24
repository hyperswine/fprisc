# Models

Small models of this project's protocols, written for the Sol Rewriting System
(SRS) that ships in `fpr`. Each states a promise as a property over every order
in which the steps can happen; the checker verifies it or prints the steps that
break it. A model is not the code: each file says in its header what it follows.

Run one from an fprisc checkout with `make srs` and `make srs-spot` built:
`./srs check PATH/TO/models/NAME.srs`. Files named `*-common.srs` and
`bool.srs` are imported by the others and are not run on their own.

| Model | Follows | Result |
| --- | --- | --- |
| `actor-call.srs` | timed calls in `std/actor.fpr`, replies carrying the request's id | verified |
| `actor-call-raw.srs` | `sendAwaitUntil`, replies with no id | violated: a late reply answers the next call, as the module's comment warns |
