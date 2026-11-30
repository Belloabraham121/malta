import React, { useEffect, useReducer, useState } from "react";
import { createRoot } from "react-dom/client";
import { createPublicClient, http, type Address } from "viem";
import { mainnet } from "viem/chains";
import { maltaHookAbi, maltaVaultAbi, poolId, type PoolKey } from "@malta/sdk";
import { Feed, Header, Heatmap, PriceChart, RaceChart, RulesPanel } from "./components.js";
import { initialState, readParams, reduce, type Msg } from "./model.js";

/**
 * Malta Watch: read-only. Decisions come from the agent feed (localhost WebSocket); prices, rules and
 * the heatmap are read straight from the RPC, so the chain view does not depend on trusting the agent.
 */
function App() {
  const params = readParams(location.search);
  const [s, dispatch] = useReducer(reduce, { ...initialState, vault: params.vault ?? "", rpcUrl: params.rpc });
  const [rules, setRules] = useState<Record<string, number | boolean> | null>(null);
  const [heat, setHeat] = useState<{ from: number; buckets: { fee0: bigint; fee1: bigint }[] }>({ from: 0, buckets: [] });

  useEffect(() => {
    let ws: WebSocket | null = null;
    let stop = false;
    const connect = () => {
      ws = new WebSocket(params.feed);
      ws.onopen = () => dispatch({ type: "open" });
      ws.onmessage = (e) => dispatch(JSON.parse(String(e.data)) as Msg);
      ws.onclose = () => {
        dispatch({ type: "close" });
        if (!stop) setTimeout(connect, 2000);
      };
    };
    connect();
    return () => {
      stop = true;
      ws?.close();
    };
  }, [params.feed]);

  useEffect(() => {
    if (!s.rpcUrl || !s.vault) return;
    const client = createPublicClient({ chain: mainnet, transport: http(s.rpcUrl) });
    const load = async () => {
      try {
        const r = await client.readContract({ address: s.vault as Address, abi: maltaVaultAbi, functionName: "getRules" });
        setRules(r as unknown as Record<string, number | boolean>);
        const [p] = await client.readContract({ address: s.vault as Address, abi: maltaVaultAbi, functionName: "position" });
        const key = (await client.readContract({ address: s.vault as Address, abi: maltaVaultAbi, functionName: "poolKey", args: [BigInt(p)] })) as PoolKey;
        const id = poolId(key);
        const [, width] = await client.readContract({ address: key.hooks, abi: maltaHookAbi, functionName: "poolConfig", args: [id] });
        const last = s.records.at(-1);
        const center = Math.floor((last?.tick ?? 0) / width);
        const from = center - 40;
        const b = await client.readContract({ address: key.hooks, abi: maltaHookAbi, functionName: "bucketTotals", args: [id, from, center + 40] });
        setHeat({ from, buckets: b.map((x) => ({ fee0: x.fee0, fee1: x.fee1 })) });
      } catch {
        /* RPC not reachable: panels show "no chain data" */
      }
    };
    void load();
    const t = setInterval(load, 5000);
    return () => clearInterval(t);
  }, [s.rpcUrl, s.vault, s.records.length > 0]);

  return (
    <>
      <Header s={s} />
      <div className="grid">
        <div>
          <PriceChart records={s.records} />
          <RaceChart records={s.records} />
        </div>
        <div>
          <RulesPanel rules={rules} records={s.records} />
          <Heatmap buckets={heat.buckets} from={heat.from} />
        </div>
        <div style={{ gridColumn: "1 / span 2" }}>
          <Feed records={s.records} />
        </div>
      </div>
    </>
  );
}

createRoot(document.getElementById("root")!).render(<App />);
