"""Build venues.json: every named pub, bar, restaurant, beer garden and club
in Greater London, from OpenStreetMap (ODbL, (c) OpenStreetMap contributors).
Runs weekly in GitHub Actions so the site never waits on Overpass."""
import json, re, sys, time, urllib.parse, urllib.request
from datetime import datetime, timezone

BBOX = "51.28,-0.52,51.70,0.34"
QUERY = f'[out:json][timeout:300];nwr["amenity"~"^(pub|bar|restaurant|biergarten|nightclub)$"]["name"]({BBOX});out center tags;'
ENDPOINTS = ["https://overpass-api.de/api/interpreter",
             "https://overpass.private.coffee/api/interpreter",
             "https://overpass.kumi.systems/api/interpreter",
             "https://maps.mail.ru/osm/tools/overpass/api/interpreter"]
PUBCO = {"greene king": "Greene King", "fuller": "Fuller's", "young": "Young's", "mitchells": "Mitchells & Butlers",
         "nicholson": "Nicholson's", "stonegate": "Stonegate", "marston": "Marston's", "shepherd neame": "Shepherd Neame",
         "samuel smith": "Samuel Smith", "sam smith": "Samuel Smith", "ember inns": "Ember Inns", "craft union": "Craft Union",
         "star pubs": "Star Pubs", "punch": "Punch", "admiral": "Admiral Taverns", "city pub": "City Pub Group"}
TYPE = {"pub": "p", "bar": "b", "restaurant": "r", "biergarten": "g", "nightclub": "n"}

def fetch():
    body = urllib.parse.urlencode({"data": QUERY}).encode()
    for attempt in range(3):
        for ep in ENDPOINTS:
            try:
                req = urllib.request.Request(ep, data=body, headers={"User-Agent": "Katta/1.0 (https://findkatta.github.io)"})
                with urllib.request.urlopen(req, timeout=330) as r:
                    d = json.load(r)
                if len(d.get("elements", [])) > 5000:
                    print(f"{ep}: {len(d['elements'])} elements"); return d
                print(f"{ep}: only {len(d.get('elements', []))} elements, trying next")
            except Exception as e:
                print(f"{ep}: {e}")
        time.sleep(60)
    sys.exit("All Overpass servers failed")

def flags(g):
    cu = (g.get("cuisine") or "").lower(); nm = (g.get("name") or "").lower()
    y = lambda k: g.get(k) in ("yes", "only")
    vg = y("diet:vegan") or "vegan" in cu or bool(re.search(r"\bvegan\b|plant[- ]?based", nm))
    vt = vg or y("diet:vegetarian") or "vegetarian" in cu or bool(re.search(r"\bveggie\b|vegetarian", nm))
    vo = g.get("diet:vegan") == "only" or g.get("diet:vegetarian") == "only" or bool(re.search("vegan|vegetarian", cu))
    return vg * 1 | vt * 2 | vo * 4 | (g.get("outdoor_seating") == "yes") * 8 | (g.get("wheelchair") == "yes") * 16 | (g.get("diet:halal") in ("yes", "only") or "halal" in cu or "halal" in nm) * 32

def main():
    d = fetch(); out = []; seen = set()
    for e in d["elements"]:
        g = e.get("tags", {}); la = e.get("lat", e.get("center", {}).get("lat")); lo = e.get("lon", e.get("center", {}).get("lon"))
        if la is None or not g.get("name"): continue
        k = (g["name"].lower(), round(la, 3), round(lo, 3))
        if k in seen: continue
        seen.add(k)
        op = (g.get("operator") or "").lower(); br = g.get("brand") or ""
        grp = next((x for x in PUBCO if x in op or x in br.lower()), None)
        o, b = "i", ""
        if grp and g["amenity"] in ("pub", "bar"): o, b = "g", PUBCO[grp]
        elif br or g.get("brand:wikidata"): o, b = "c", br or g["name"]
        out.append([g["name"], TYPE[g["amenity"]], round(la, 5), round(lo, 5), o, b, g.get("cuisine") or "", flags(g)])
    out.sort(key=lambda r: (r[2], r[3]))
    doc = {"at": datetime.now(timezone.utc).strftime("%Y-%m-%d"), "src": "(c) OpenStreetMap contributors, ODbL", "v": out}
    with open("venues.json", "w", encoding="utf-8") as f:
        json.dump(doc, f, ensure_ascii=False, separators=(",", ":"))
    print(f"wrote {len(out)} venues")

if __name__ == "__main__":
    main()
