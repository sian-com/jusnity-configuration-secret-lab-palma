import { LAB_CONFIG } from "./config.js";

async function loadUnits() {
  const res = await fetch(LAB_CONFIG.publicApiBase + "/units");
  const data = await res.json();
  const tbody = document.querySelector("#unit-table tbody");
  for (const u of data.items) {
    const tr = document.createElement("tr");
    for (const v of [u.unit_code, u.site_name, u.size_label, u.monthly_fee]) {
      const td = document.createElement("td");
      td.textContent = String(v);
      tr.appendChild(td);
    }
    tbody.appendChild(tr);
  }
}

async function requestQuote(unitCode, months) {
  const res = await fetch(LAB_CONFIG.publicApiBase + "/quote", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ unit_code: unitCode, months: months }),
  });
  return res.json();
}

// 旧・スタッフ向けの申込一覧（現在の画面からは呼ばれていない。削除漏れ）
export async function legacyListApplications() {
  const res = await fetch(LAB_CONFIG.legacyPartnerBase + "/applications", {
    headers: { "X-Partner-Secret": LAB_CONFIG.legacyPartnerSecret },
  });
  return res.json();
}

document.addEventListener("DOMContentLoaded", () => {
  loadUnits();
  document.querySelector("#quote-form").addEventListener("submit", async (ev) => {
    ev.preventDefault();
    const f = ev.target;
    const result = await requestQuote(f.unit_code.value, Number(f.months.value));
    document.querySelector("#quote-result").textContent = JSON.stringify(result, null, 2);
  });
});
