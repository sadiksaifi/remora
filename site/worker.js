// /download sends the visitor to the DMG of the latest release, so the page needs no file name or version.
// The address comes from appcast.xml, the feed Remora itself updates from. The release workflow checks that
// the feed offers the DMG it publishes.
const releases = "https://github.com/sadiksaifi/remora/releases";

const schemaPath = /^\/schema-store\/(v(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2})\/(connections|settings)\.json$/;

async function serveSchema(request, tag, name) {
    if (request.method !== "GET" && request.method !== "HEAD") {
        return new Response(null, { status: 405, headers: { Allow: "GET, HEAD" } });
    }
    try {
        const upstream = await fetch(`${releases}/download/${tag}/${name}.json`, {
            cf: { cacheEverything: true, cacheTtlByStatus: { "200": 86400, "300-599": 0 } },
            signal: AbortSignal.timeout(5000),
        });
        if (upstream.status === 404) return new Response("Schema not found", { status: 404 });
        if (upstream.status === 200) {
            return new Response(request.method === "HEAD" ? null : upstream.body, {
                headers: {
                    "Content-Type": "application/schema+json",
                    "Access-Control-Allow-Origin": "*",
                    "Cache-Control": "public, max-age=31536000, immutable",
                },
            });
        }
    } catch {}
    return new Response("Schema temporarily unavailable", { status: 502 });
}

export default {
    async fetch(request) {
        const path = new URL(request.url).pathname;
        const schema = path.match(schemaPath);
        if (schema) return serveSchema(request, schema[1], schema[2]);
        if (path !== "/download") return new Response("Not found", { status: 404 });
        // If GitHub fails, stalls for five seconds, or names a file outside this repository's releases, show the release page.
        let dmg;
        try {
            // Cloudflare keeps the feed for five minutes, so most downloads make no request to GitHub.
            const feed = await fetch(`${releases}/latest/download/appcast.xml`, {
                cf: { cacheTtl: 300, cacheEverything: true },
                signal: AbortSignal.timeout(5000),
            });
            // The release notes sit in a CDATA block before the enclosure, and could quote another one.
            if (feed.ok) dmg = (await feed.text()).replace(/<!\[CDATA\[[\s\S]*?\]\]>/g, "").match(/<enclosure[^>]*\surl="([^"]+\.dmg)"/)?.[1];
        } catch {}
        return Response.redirect(dmg?.startsWith(`${releases}/download/`) ? dmg : `${releases}/latest`, 302);
    },
};
