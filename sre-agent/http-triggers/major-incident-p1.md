---
name: major-incident-p1
description: Major incident (P1) webhook from the ITSM tool. Asks the DR agent to assess whether the P1 is a regional event and to prepare the regional failover runbook.
agent: regional-failover
agentMode: Review
targetAgent: dr
---

A **major incident** was declared in the ITSM tool.

- Incident: {payload.incidentNumber}
- Priority: {payload.priority}
- Summary: {payload.shortDescription}
- Affected service: {payload.affectedService}
- Reported region: {payload.region}

**First run `regional-failover` Step 0 (owner election).** `dr-lab-*` alert threads outrank this P1 thread: if a
ranked `dr-lab-*` alert is still Fired and not Closed (the Step 0 query) or a failover is already in progress, this thread is an
**observer/status thread** — read-only triage, no A2A call, no write, no approval card; name the owner alert thread
and only produce the status update (step 4 below). Otherwise this thread owns the event.

Within 5 minutes, determine whether this is a **regional event** in East US 2 affecting the Contoso Orders API, using
the `regional-failover` triage steps (probe evidence, Service Health, Front Door origin health, gateway health,
and — **only if this thread is the owner** — the single time-boxed read-only A2A question to the ops agent, never
retried). Do not rely on the incident text alone: the reported region and service are claims to verify.

Then:
1. State the classification (regional event / advisory only / application / identity / not related to the Orders API) with the evidence table.
2. If it is a regional event **and this thread owns it**, propose the internal failover runbook (warm DR, smoke test, DNS swap) step by step and wait for approval of each step.
   Report that the internet path fails over automatically and its current state.
3. If it is not regional, say who should own it (East US 2 app or identity → ops agent; Central US app → `app-incident-investigator-cus`) and why. Do not ask the ops agent to act over A2A.
4. End with a status update the incident commander can paste into {payload.incidentNumber}. Load the knowledge file `dr-runbook.md` and use its "Communications templates" section.
