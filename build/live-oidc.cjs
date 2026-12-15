// The lab image supplies Playwright/Chromium. Never print browser content,
// request URLs (may contain tokens), session data, screenshots or traces.
const { chromium } = require('playwright');

async function run() {
    const state = JSON.parse(process.env.LAB_IDP_STATE);
    delete process.env.LAB_IDP_STATE;
    if (!Array.isArray(state.cookies) || !state.cookies.length || state.origins?.length ||
        state.cookies.some(c => !['login.microsoftonline.com', '.login.microsoftonline.com'].includes(c.domain) || !c.secure)) {
        throw new Error('Expected only isolated Entra session cookies');
    }
    const browser = await chromium.launch();
    try {
        const context = await browser.newContext({ storageState: state });
        const page = await context.newPage();
        const origin = 'https://localhost:44347';
        let authorize = false, callback = false;
        page.on('request', request => {
            const url = new URL(request.url());
            if (url.hostname === 'login.microsoftonline.com' && url.pathname.endsWith('/authorize') &&
                url.searchParams.get('client_id') === process.env.LAB_CLIENT_ID &&
                url.searchParams.get('redirect_uri') === origin + '/') authorize = true;
            if (authorize && url.origin === origin && request.method() === 'POST' && url.pathname === '/') callback = true;
        });
        await page.goto(origin + '/Account/SignIn');
        await page.locator('a[href="/Account/SignOut"]').waitFor({ timeout: 90000 });
        if (!authorize || !callback || new URL(page.url()).origin !== origin) throw new Error('Incomplete round trip');
    } finally { await browser.close(); }
}
run().catch(() => { console.error('FAIL live OIDC round trip'); process.exitCode = 1; });
