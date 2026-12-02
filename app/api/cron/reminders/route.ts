import { NextResponse } from "next/server"
import { deliverPendingPush } from "@/lib/server/push"
import { createAdminClient } from "@/lib/supabase/server"

export const dynamic = "force-dynamic"

/**
 * Rappels de 9 h (heure de Paris) : görev (veille de la date limite, récapitulatif lundi et jeudi)
 * et événements du lendemain. Les notifications sont créées par la fonction SQL send_reminders,
 * puis envoyées en push comme les autres.
 *
 * Vercel déclenche cette route à 7 h et 8 h UTC (vercel.json) : seule l'exécution tombée à 9 h à Paris
 * agit, ce qui suit le changement d'heure. La base n'agit qu'une fois par jour (table reminder_runs).
 */
export async function GET(request: Request) {
  const secret = process.env.CRON_SECRET
  if (!secret || request.headers.get("authorization") !== `Bearer ${secret}`) {
    return NextResponse.json({ error: "unauthorized" }, { status: 401 })
  }
  const parisHour = Number(new Intl.DateTimeFormat("en-GB", { timeZone: "Europe/Paris", hour: "2-digit", hourCycle: "h23" }).format(new Date()))
  if (parisHour !== 9) return NextResponse.json({ skipped: `${parisHour}h à Paris` })

  const { data: created, error } = await createAdminClient().rpc("send_reminders")
  if (error) return NextResponse.json({ error: error.message }, { status: 500 })
  return NextResponse.json({ created, sent: created ? await deliverPendingPush() : 0 })
}
