import type { Metadata } from "next";
import { BalancesConsole } from "../../components/balances-console";

export const metadata: Metadata = {
  title: "Balances — RNG Labs",
  description: "RNG token balances, prepaid beacon credit and fair-play reservations by account.",
};

export default function BalancesPage() {
  return <BalancesConsole />;
}
