#!/usr/bin/env -S npx tsx
/** Prints the CLI's first screen (before Start) as plain text, for docs and checks. */
import React from "react";
import { render } from "ink-testing-library";
import { Screen } from "../packages/cli/src/App.js";
import { setupControls } from "../packages/cli/src/controls.js";

const width = Number(process.argv[2] ?? 130);
const frame = render(
  <Screen
    title="malta ── not started ── vault none ── brain fast"
    records={[]}
    snap={{ state: null, heat: null, wallet: null }}
    controls={setupControls()}
    agent={{ running: false, paused: false, replaying: false }}
    output={[]}
    input=""
    menu={null}
    busy={false}
    confirming={null}
    width={width}
  />,
).lastFrame();
console.log(frame);
process.exit(0);
