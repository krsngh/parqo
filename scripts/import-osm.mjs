// Builds src/data/osmSpots.ts from OpenStreetMap: every parking lot and EV
// charger inside the National Capital Territory of Delhi.
//
//   node scripts/import-osm.mjs            # download from Overpass and write
//   node scripts/import-osm.mjs a.json b.json   # use saved Overpass responses
//
// Data © OpenStreetMap contributors, available under the ODbL. Prices from OSM
// are only "paid / free", so every imported spot is marked unverified until
// someone checks it on the ground.
import { readFileSync, writeFileSync } from "node:fs";

const OVERPASS = "https://overpass-api.de/api/interpreter";
const UA = "parqo-data-import (github.com/krsngh/parqo)";
const SPOTS_QUERY =
  '[out:json][timeout:120];area["ISO3166-2"="IN-DL"]->.d;' +
  '(nwr["amenity"="parking"](area.d);nwr["amenity"="charging_station"](area.d););out center tags;';
const PLACES_QUERY =
  '[out:json][timeout:120];area["ISO3166-2"="IN-DL"]->.d;' +
  'node["place"~"^(suburb|neighbourhood|quarter)$"](area.d);out;';

async function overpass(query) {
  const res = await fetch(OVERPASS, {
    method: "POST",
    headers: { "User-Agent": UA, "Content-Type": "application/x-www-form-urlencoded" },
    body: "data=" + encodeURIComponent(query),
  });
  if (!res.ok) throw new Error(`Overpass ${res.status}`);
  return res.json();
}

const [spotsFile, placesFile] = process.argv.slice(2);
const spotData = spotsFile ? JSON.parse(readFileSync(spotsFile, "utf8")) : await overpass(SPOTS_QUERY);
const placeData = placesFile ? JSON.parse(readFileSync(placesFile, "utf8")) : await overpass(PLACES_QUERY);

const places = placeData.elements
  .filter((p) => p.tags?.name)
  .map((p) => ({ name: p.tags["name:en"] || p.tags.name, lat: p.lat, lng: p.lon }));

function metres(a, b) {
  const r = 6371000;
  const dLat = ((b.lat - a.lat) * Math.PI) / 180;
  const dLng = ((b.lng - a.lng) * Math.PI) / 180;
  const h =
    Math.sin(dLat / 2) ** 2 +
    Math.cos((a.lat * Math.PI) / 180) * Math.cos((b.lat * Math.PI) / 180) * Math.sin(dLng / 2) ** 2;
  return 2 * r * Math.asin(Math.sqrt(h));
}

function nearestPlace(pt) {
  let best = null;
  let bestD = Infinity;
  for (const p of places) {
    const d = metres(pt, p);
    if (d < bestD) [best, bestD] = [p, d];
  }
  return best && bestD < 3000 ? best.name : "Delhi";
}

// Our own hand-checked spots win over OSM duplicates within 80 m.
const curatedSrc = readFileSync("src/data/spots.ts", "utf8");
const curated = [...curatedSrc.matchAll(/lat:\s*([\d.]+),\s*lng:\s*([\d.]+)/g)].map((m) => ({
  lat: Number(m[1]),
  lng: Number(m[2]),
}));

const PARKING_TYPE = {
  surface: "Surface lot",
  "multi-storey": "Multilevel parking",
  underground: "Underground parking",
  street_side: "Street parking",
  lane: "Street parking",
  sheds: "Covered parking",
  rooftop: "Rooftop parking",
};

function connectors(tags) {
  const found = [];
  if (tags["socket:type2_combo"] || tags["socket:ccs"]) found.push("CCS2 (DC)");
  if (tags["socket:chademo"]) found.push("CHAdeMO (DC)");
  if (tags["socket:type2"]) found.push("Type 2 (AC)");
  if (tags["socket:gb_t"] || tags["socket:gbt"]) found.push("GB/T");
  if (tags["socket:type1"]) found.push("Type 1 (AC)");
  if (tags["socket:bharat_ac001"] || tags["socket:ac001"]) found.push("Bharat AC-001");
  if (tags["socket:bharat_dc001"] || tags["socket:dc001"]) found.push("Bharat DC-001");
  return found.length ? found.join(", ") : null;
}

function maxKw(tags) {
  let best = null;
  for (const [k, v] of Object.entries(tags)) {
    if (!/^socket:.+:output$|^charging_station:output$/.test(k)) continue;
    const m = /([\d.]+)\s*kW/i.exec(v);
    if (m) best = Math.max(best ?? 0, Number(m[1]));
  }
  return best;
}

const out = [];
for (const e of spotData.elements) {
  const tags = e.tags ?? {};
  const lat = e.lat ?? e.center?.lat;
  const lng = e.lon ?? e.center?.lon;
  if (lat == null || lng == null) continue;
  if (["private", "no"].includes(tags.access)) continue;
  const pt = { lat, lng };
  if (curated.some((c) => metres(c, pt) < 80)) continue;

  const area = nearestPlace(pt);
  const isCharger = tags.amenity === "charging_station";
  const type = isCharger ? "EV charging" : PARKING_TYPE[tags.parking] ?? "Parking";
  const ownName = tags["name:en"] || tags.name || (isCharger ? tags.operator || tags.brand : null);
  const name = ownName ? `${ownName}` : `${type} · ${area}`;

  const free = tags.fee === "no";
  const customers = tags.access === "customers" ? " Customers only." : "";
  let priceNote;
  if (isCharger) priceNote = "Charging price set by the operator. Parking price not verified yet.";
  else if (free) priceNote = "Free, per OpenStreetMap. Not verified yet.";
  else if (tags.fee === "yes") priceNote = "Paid. Likely the MCD standard ₹20/hr, not verified yet.";
  else priceNote = "Price not verified yet. MCD on-street parking is usually ₹20/hr.";

  out.push({
    id: `osm-${e.type[0]}${e.id}`,
    name: name.length > 60 ? name.slice(0, 57) + "…" : name,
    lat: Number(lat.toFixed(6)),
    lng: Number(lng.toFixed(6)),
    status: "unknown",
    verified: false,
    type,
    ownership: "public",
    pricePerHour: free ? 0 : 20,
    priceNote: priceNote + customers,
    charging: isCharger,
    connectorType: isCharger ? connectors(tags) ?? "Connector not listed" : null,
    chargingSpeedKw: isCharger ? maxKw(tags) : null,
    availability: null,
  });
}

out.sort((a, b) => a.id.localeCompare(b.id));

// Several unnamed lots share an area; number them so every name is unique.
const curatedNames = new Set([...curatedSrc.matchAll(/name:\s*"([^"]+)"/g)].map((m) => m[1]));
const seen = new Map();
for (const s of out) {
  const n = (seen.get(s.name) ?? 0) + 1;
  seen.set(s.name, n);
  if (n > 1 || curatedNames.has(s.name)) s.name = `${s.name} ${n + (curatedNames.has(s.name) ? 1 : 0)}`;
}
const header = `// Generated by scripts/import-osm.mjs on ${new Date().toISOString().slice(0, 10)}. Do not edit by hand.
// Data © OpenStreetMap contributors, ODbL 1.0 (https://www.openstreetmap.org/copyright).
import type { Spot } from "./spots";

export const osmSpots: Spot[] = `;
writeFileSync("src/data/osmSpots.ts", header + JSON.stringify(out, null, 2) + ";\n", "utf8");
console.log(
  `wrote ${out.length} spots: ${out.filter((s) => !s.charging).length} parking, ${out.filter((s) => s.charging).length} chargers`,
);
