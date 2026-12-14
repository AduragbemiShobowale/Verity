// Test receiver for Verity webhooks (functional test 21). It returns exactly what it received: the raw body,
// the event and delivery headers, and the signature header, so the database can check the signature against
// the endpoint's secret. It stores nothing and accepts only small JSON bodies.
// verify_jwt is off because webhooks carry no Supabase session; the signature is what authenticates them.
Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return new Response('POST only', { status: 405 })
  const body = await req.text()
  if (body.length > 10000) return new Response('Too large', { status: 413 })
  console.log('webhook received', req.headers.get('x-verity-event'), req.headers.get('x-verity-delivery'))
  return new Response(JSON.stringify({
    received: true,
    event: req.headers.get('x-verity-event'),
    delivery: req.headers.get('x-verity-delivery'),
    signature: req.headers.get('x-verity-signature'),
    body,
  }), { headers: { 'Content-Type': 'application/json' } })
})
