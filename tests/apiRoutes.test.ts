import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";
import { GET as geocodeGET } from "@/app/api/geocode/route";
import { GET as routeGET } from "@/app/api/route/route";
import { resetRateLimits } from "@/lib/server/rateLimit";

const fetchMock = vi.fn();

beforeEach(() => {
  resetRateLimits();
  fetchMock.mockReset();
  vi.stubGlobal("fetch", fetchMock);
});

afterEach(() => vi.unstubAllGlobals());

function request(path: string, ip = "203.0.113.7"): NextRequest {
  return new NextRequest(`http://localhost${path}`, {
    headers: { "x-forwarded-for": ip },
  });
}

function upstreamJson(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

// Connaught Place to India Gate, about 2.5 km apart.
const CP = "28.6315,77.2167";
const INDIA_GATE = "28.6129,77.2295";

describe("GET /api/route", () => {
  it.each([
    ["missing points", "/api/route"],
    ["a point with no longitude", `/api/route?from=28.63&to=${INDIA_GATE}`],
    ["a non-numeric point", `/api/route?from=abc,def&to=${INDIA_GATE}`],
    ["a point outside India", `/api/route?from=51.5074,-0.1278&to=${INDIA_GATE}`],
    ["a trip over 150 km (Delhi to Jaipur)", `/api/route?from=${CP}&to=26.9124,75.7873`],
  ])("rejects %s without calling the routing server", async (_, path) => {
    const res = await routeGET(request(path));
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: "invalid_points" });
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("asks OSRM in lng,lat order and returns the path as [lat, lng]", async () => {
    fetchMock.mockResolvedValue(
      upstreamJson({
        routes: [{ geometry: { coordinates: [[77.2167, 28.6315], [77.2295, 28.6129]] } }],
      }),
    );

    const res = await routeGET(request(`/api/route?from=${CP}&to=${INDIA_GATE}`));

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ path: [[28.6315, 77.2167], [28.6129, 77.2295]] });
    expect(String(fetchMock.mock.calls[0][0])).toContain(
      "/route/v1/driving/77.2167,28.6315;77.2295,28.6129",
    );
  });

  it("maps upstream problems to 404 or 502", async () => {
    const path = `/api/route?from=${CP}&to=${INDIA_GATE}`;

    fetchMock.mockResolvedValueOnce(upstreamJson({ routes: [] }));
    expect((await routeGET(request(path))).status).toBe(404);

    fetchMock.mockResolvedValueOnce(upstreamJson({ message: "busy" }, 503));
    expect(await (await routeGET(request(path))).json()).toEqual({ error: "upstream_error" });

    fetchMock.mockRejectedValueOnce(new Error("timeout"));
    expect(await (await routeGET(request(path))).json()).toEqual({ error: "upstream_unreachable" });
  });

  it("rate limits each client to 30 requests a minute", async () => {
    for (let i = 0; i < 30; i++) {
      expect((await routeGET(request("/api/route"))).status).toBe(400);
    }
    const blocked = await routeGET(request("/api/route"));
    expect(blocked.status).toBe(429);
    expect(Number(blocked.headers.get("Retry-After"))).toBeGreaterThan(0);

    expect((await routeGET(request("/api/route", "198.51.100.2"))).status).toBe(400);
  });
});

describe("GET /api/geocode", () => {
  it.each([
    ["an empty query", ""],
    ["a one-letter query", "a"],
    ["a query over 120 characters", "x".repeat(121)],
  ])("rejects %s without calling Nominatim", async (_, q) => {
    const res = await geocodeGET(request(`/api/geocode?q=${encodeURIComponent(q)}`));
    expect(res.status).toBe(400);
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("returns the first Nominatim match as numbers", async () => {
    fetchMock.mockResolvedValue(
      upstreamJson([
        { lat: "28.5677", lon: "77.2431" },
        { lat: "19.0760", lon: "72.8777" },
      ]),
    );

    const res = await geocodeGET(request("/api/geocode?q=Lajpat%20Nagar"));

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ lat: 28.5677, lng: 77.2431 });
    const [url, init] = fetchMock.mock.calls[0];
    expect(new URL(String(url)).searchParams.get("countrycodes")).toBe("in");
    expect(init.headers["User-Agent"]).toMatch(/^Parqo\/1\.0 \(/);
  });

  it("maps no match to 404 and upstream failures to 502", async () => {
    fetchMock.mockResolvedValueOnce(upstreamJson([]));
    expect((await geocodeGET(request("/api/geocode?q=nowhere"))).status).toBe(404);

    fetchMock.mockResolvedValueOnce(upstreamJson({ error: "busy" }, 503));
    expect((await geocodeGET(request("/api/geocode?q=Saket"))).status).toBe(502);

    fetchMock.mockRejectedValueOnce(new Error("offline"));
    expect((await geocodeGET(request("/api/geocode?q=Saket"))).status).toBe(502);
  });
});
