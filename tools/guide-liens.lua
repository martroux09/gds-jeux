-- Filtre pandoc : dans la page web du guide, les liens vers GUIDE.md / GUIDE.en.md
-- pointent vers les pages .html correspondantes.
function Link(el)
  el.target = el.target:gsub('^(GUIDE[%w%.]*)%.md$', '%1.html')
  return el
end
