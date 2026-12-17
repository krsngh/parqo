import { afterEach, describe, expect, it, vi } from "vitest";
import { fetchDrivingRoute, geocode } from "@/lib/routing";

function mockFetch(impl: (url: string) => Promise<Response>) {
  const fn = vi.fn(impl);
  vi.stubGlobal("fetch", fn);
  return fn;
}

const json = (body: unknown, status = 200) =>
  Promise.resolve(new Response(JSON.stringify(body), { status }));

afterEach(() => vi.unstubAllGlobals());

describe("geocode", () => {
  it("calls our API with the encoded query and returns [lat, lng]", async () => {
    const fetchMock = mockFetch(() => json({ lat: 28.6139, lng: 77.209 }));
    await expect(geocode("Connaught Place, Delhi & NCR")).resolves.toEqual([28.6139, 77.209]);
    expect(fetchMock).toHaveBeenCalledWith(
      "/api/geocode?q=Connaught%20Place%2C%20Delhi%20%26%20NCR",
    );
  });

  it("returns null when the place is not found", async () => {
    mockFetch(() => json({ error: "not_found" }, 404));
    await expect(geocode("nowhere")).resolves.toBeNull();
  });

  it("returns null when the network fails", async () => {
    mockFetch(() => Promise.reject(new TypeError("Failed to fetch")));
    await expect(geocode("Saket")).resolves.toBeNull();
  });
});

describe("fetchDrivingRoute", () => {
  it("sends from/to as lat,lng and returns the path", async () => {
    const path = [
      [28.6, 77.2],
      [28.61, 77.21],
    ];
    const fetchMock = mockFetch(() => json({ path }));
    await expect(fetchDrivingRoute([28.6, 77.2], [28.61, 77.21])).resolves.toEqual(path);

    const url = new URL(fetchMock.mock.calls[0][0], "http://localhost");
    expect(url.pathname).toBe("/api/route");
    expect(url.searchParams.get("from")).toBe("28.6,77.2");
    expect(url.searchParams.get("to")).toBe("28.61,77.21");
  });

  it("returns null on a rate-limited or upstream error response", async () => {
    mockFetch(() => json({ error: "rate_limited" }, 429));
    await expect(fetchDrivingRoute([28.6, 77.2], [28.61, 77.21])).resolves.toBeNull();
    mockFetch(() => json({ error: "upstream_error" }, 502));
    await expect(fetchDrivingRoute([28.6, 77.2], [28.61, 77.21])).resolves.toBeNull();
  });

  it("returns null when the network fails", async () => {
    mockFetch(() => Promise.reject(new TypeError("Failed to fetch")));
    await expect(fetchDrivingRoute([28.6, 77.2], [28.61, 77.21])).resolves.toBeNull();
  });
});
