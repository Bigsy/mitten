// One fresh Parcel order using Node's built-in fetch and startup TLS/proxy settings.
const [origin, marker, quantity] = process.argv.slice(2);
try {
    const reply = await fetch(new URL("/v1/orders", origin), {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Mitten-Test": marker },
        body: JSON.stringify({ quantity: Number(quantity) }),
        redirect: "error",
        signal: AbortSignal.timeout(6000),
    });
    const body = await reply.json();
    if (reply.headers.get("X-Mitten-Test") !== marker) throw new Error();
    console.log(JSON.stringify({ status: reply.status, body }));
} catch (error) {
    const code = error.cause?.code;
    const known = ["UNABLE_TO_VERIFY_LEAF_SIGNATURE", "UNABLE_TO_GET_ISSUER_CERT_LOCALLY",
        "SELF_SIGNED_CERT_IN_CHAIN", "DEPTH_ZERO_SELF_SIGNED_CERT"];
    console.log(JSON.stringify({ error: known.includes(code) ? code : "requestFailed" }));
    process.exitCode = 1;
}
