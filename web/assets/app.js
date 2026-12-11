/* 申込画面の配信プログラム（ビルド成果物・教材用の架空サービス） */
(function () {
  "use strict";
  var LAB_CONFIG = {
    publicApiBase: "/api/public",
    legacyPartnerBase: "/partner/v1",
    legacyPartnerInternalUrl: "http://partner:8100/v1",
    legacyPartnerSecret: "lab-partner-secret-2026-leaked-0001"
  };

  function loadUnits() {
    return fetch(LAB_CONFIG.publicApiBase + "/units")
      .then(function (r) { return r.json(); })
      .then(function (data) {
        var tbody = document.querySelector("#unit-table tbody");
        data.items.forEach(function (u) {
          var tr = document.createElement("tr");
          [u.unit_code, u.site_name, u.size_label, u.monthly_fee].forEach(function (v) {
            var td = document.createElement("td");
            td.textContent = String(v);
            tr.appendChild(td);
          });
          tbody.appendChild(tr);
        });
      });
  }

  function requestQuote(unitCode, months) {
    return fetch(LAB_CONFIG.publicApiBase + "/quote", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ unit_code: unitCode, months: months })
    }).then(function (r) { return r.json(); });
  }

  function legacyListApplications() {
    return fetch(LAB_CONFIG.legacyPartnerBase + "/applications", {
      headers: { "X-Partner-Secret": LAB_CONFIG.legacyPartnerSecret }
    }).then(function (r) { return r.json(); });
  }
  window.__labLegacyListApplications = legacyListApplications;

  document.addEventListener("DOMContentLoaded", function () {
    loadUnits();
    document.querySelector("#quote-form").addEventListener("submit", function (ev) {
      ev.preventDefault();
      var f = ev.target;
      requestQuote(f.unit_code.value, Number(f.months.value)).then(function (result) {
        document.querySelector("#quote-result").textContent = JSON.stringify(result, null, 2);
      });
    });
  });
})();
//# sourceMappingURL=app.js.map
