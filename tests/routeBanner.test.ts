// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import TopBar from "@/components/TopBar";
import { useRoute } from "@/hooks/useRoute";
import type { LatLng } from "@/lib/routing";

const ORIGIN: LatLng = [28.6139, 77.209];
const noop = () => {};

function SearchBar() {
  const route = useRoute(ORIGIN, noop);
  return createElement(TopBar, {
    isLive: false,
    searchValue: route.searchValue,
    onSearchChange: route.setSearchValue,
    onSearchSubmit: route.search,
    routeLoading: route.loading,
    destinationName: route.destination?.name ?? null,
    routeReady: route.routePath !== null,
    onClearRoute: route.clear,
    categoryFilter: "all",
    onCategoryChange: noop,
    watchedCount: 0,
    sortMode: "nearest",
    onSortChange: noop,
    showSort: true,
    showLocationBanner: false,
    onDismissLocationBanner: noop,
  });
}

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status });

let root: Root;
let container: HTMLElement;

beforeEach(() => {
  vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
  container = document.body.appendChild(document.createElement("div"));
  root = createRoot(container);
  act(() => root.render(createElement(SearchBar)));
});

afterEach(() => {
  act(() => root.unmount());
  container.remove();
  vi.unstubAllGlobals();
});

async function searchFor(place: string, routeResponse: () => Response) {
  vi.stubGlobal("fetch", async (url: string) =>
    url.startsWith("/api/geocode") ? json({ lat: 28.5677, lng: 77.2431 }) : routeResponse(),
  );
  const input = container.querySelector("input")!;
  const setValue = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
  act(() => {
    setValue.call(input, place);
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await act(async () => {
    container.querySelector<HTMLButtonElement>('[aria-label="Get route"]')!.click();
  });
  await vi.waitFor(() => expect(container.querySelector('[role="status"]')).not.toBeNull());
  return container.querySelector('[role="status"]')!.textContent;
}

describe("route banner", () => {
  it("says spots are along the way once the route loads", async () => {
    const path = [ORIGIN, [28.5677, 77.2431]];
    await expect(searchFor("Lajpat Nagar", () => json({ path }))).resolves.toBe(
      "Showing spots along the way to Lajpat Nagar",
    );
  });

  it("says the route is unavailable when it can't be fetched", async () => {
    await expect(
      searchFor("Lajpat Nagar", () => json({ error: "upstream_error" }, 502)),
    ).resolves.toBe("No route to Lajpat Nagar right now — search again to retry");
  });
});
