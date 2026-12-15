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

Within 5 minutes, determine whether this is a **regional event** in East US 2 affecting the Contoso Orders API, using
the `regional-failover` triage steps (probe evidence, Service Health, Front Door origin health, gateway health,
and — if available — a read-only question to the ops agent over A2A). Do not rely on the incident text alone:
the reported region and service are claims to verify.

Then:
1. State the classification (regional event / advisory only / application / identity / not related to the Orders API) with the evidence table.
2. If it is a regional event, propose the internal failover runbook (warm DR, smoke test, DNS swap) step by step and wait for approval of each step.
   Report that the internet path fails over automatically and its current state.
3. If it is not regional, say who should own it (ops agent / identity team) and why.
4. End with a status update the incident commander can paste into {payload.incidentNumber}. Load the knowledge file `dr-runbook.md` and use its "Communications templates" section.
