fetch("/api/billing/intro-offer")
  .then(response => response.ok ? response.json() : null)
  .then(offer => {
    if (offer?.available === true) document.getElementById("annual-intro-offer").hidden = false;
  })
  .catch(() => {});
