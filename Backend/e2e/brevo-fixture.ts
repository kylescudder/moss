// A loopback stand-in for Brevo's transactional email endpoint. The API keeps
// its real email sender, budgets and templates; only the outbound request to
// api.brevo.com lands here (through BREVO_API_URL), so end-to-end runs can
// follow verification and reset links without sending real mail.

export type CapturedEmail = {
  to: string
  subject: string
  html: string
  links: string[]
}

export type BrevoFixture = {
  url: string
  messages: CapturedEmail[]
  /** Resolves with the newest message to `email` whose links match `pattern`. */
  waitForLink(
    email: string,
    pattern: RegExp,
    timeoutMs?: number
  ): Promise<string>
  stop(): Promise<void>
}

export function startBrevoFixture(apiKey: string): BrevoFixture {
  const messages: CapturedEmail[] = []
  const server = Bun.serve({
    hostname: '127.0.0.1',
    port: 0,
    async fetch(request) {
      const url = new URL(request.url)
      if (request.method !== 'POST' || url.pathname !== '/v3/smtp/email')
        return new Response('Not found', { status: 404 })
      if (request.headers.get('api-key') !== apiKey)
        return Response.json({ code: 'unauthorized' }, { status: 401 })
      const body = (await request.json()) as {
        to?: { email?: string }[]
        subject?: string
        htmlContent?: string
      }
      const html = body.htmlContent ?? ''
      const links = [...html.matchAll(/href="([^"]+)"/g)].map((match) =>
        match[1]!.replaceAll('&amp;', '&')
      )
      for (const recipient of body.to ?? [])
        messages.push({
          to: (recipient.email ?? '').toLowerCase(),
          subject: body.subject ?? '',
          html,
          links
        })
      return Response.json(
        { messageId: `<e2e-${messages.length}@example.test>` },
        { status: 201 }
      )
    }
  })
  return {
    url: `http://127.0.0.1:${server.port}`,
    messages,
    async waitForLink(email, pattern, timeoutMs = 10_000) {
      const deadline = Date.now() + timeoutMs
      const address = email.toLowerCase()
      while (Date.now() < deadline) {
        for (const message of [...messages].reverse()) {
          if (message.to !== address) continue
          const link = message.links.find((candidate) =>
            pattern.test(candidate)
          )
          if (link) return link
        }
        await Bun.sleep(50)
      }
      throw new Error(`No email to ${email} with a link matching ${pattern}`)
    },
    async stop() {
      await server.stop(true)
    }
  }
}
