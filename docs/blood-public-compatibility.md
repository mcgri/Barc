# X and Twitter in native Blood

**31 December 2026 · macOS 27.0.1 · Apple Silicon · Blood v0.1.13 native helper**

Both homepages rendered X’s signed-out screen. The main usability issue was a QR card obscuring cookie choices.

| Public HTTPS addresses | Final page and visible content | Wheel down and back (CSS px) |
| --- | --- | --- |
| `x.com/`, `twitter.com/` | `x.com/` showed “Happening now.”, the X logo, sign-in options, an empty email or username field and a cookie banner. No timeline appeared. | 0 → 51 → 0, the full scroll range |
| `x.com/tos`, `twitter.com/tos` | `x.com/en/tos` showed readable Terms of Service text and two fixed sidebars. | 0 → 460 → 0 |

A native click on the terms page’s “2. Privacy” anchor scrolled to y = 3265, revealing the heading and highlighting the matching sidebar entry.

At 1100 × 680 the app-download QR card partly obscured both cookie button labels even after scrolling. At 1440 × 900 (2×) the card still overlapped the buttons but the labels were readable. At 740 × 680 (2×) the card disappeared. Neither choice was clicked.

## Recommended fallback

Keep **Return to WebKit** visible after load. The signed-out screen appeared at `/` without a login path or navigation error. For overlapping controls, suggest narrowing the window. If the user switched from another page, offer **Back to original page** using the original safe address. Explain that sessions are separate and let the user choose whether to switch.

## Verification

A standalone Swift probe used Barc’s sandboxed `BloodTabSession`, public HTTPS policy and fresh disposable contexts with continuity disabled. All four native surfaces showed content by 3 seconds at 1100 × 680 (1×). At 12 seconds each document reported complete. With ±460 wheel input, surface and DOM offsets agreed and scrolling back restored byte-identical frames.

No installed app, user profiles, sign-in attempts, session transfers or posts were involved. Signed-in behavior and WebKit fallback remain untested.
