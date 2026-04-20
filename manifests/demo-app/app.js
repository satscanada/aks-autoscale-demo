const express = require('express');
const app = express();
app.use(express.json());

const store = new Map();
let idCounter = 1;

function simulateWork(ms = 10) {
  const end = Date.now() + ms;
  while (Date.now() < end) {}
}

app.get('/health', (req, res) => res.json({ status: 'ok' }));
app.get('/ready',  (req, res) => res.json({ status: 'ready' }));

app.post('/items', (req, res) => {
  simulateWork(5);
  const item = { id: idCounter++, ...req.body, createdAt: new Date() };
  store.set(item.id, item);
  res.status(201).json(item);
});

app.get('/items', (req, res) => {
  simulateWork(3);
  res.json(Array.from(store.values()));
});

app.get('/items/:id', (req, res) => {
  simulateWork(3);
  const item = store.get(parseInt(req.params.id));
  if (!item) return res.status(404).json({ error: 'Not found' });
  res.json(item);
});

app.put('/items/:id', (req, res) => {
  simulateWork(5);
  const id = parseInt(req.params.id);
  if (!store.has(id)) return res.status(404).json({ error: 'Not found' });
  const updated = { ...store.get(id), ...req.body, updatedAt: new Date() };
  store.set(id, updated);
  res.json(updated);
});

app.delete('/items/:id', (req, res) => {
  simulateWork(3);
  const id = parseInt(req.params.id);
  if (!store.delete(id)) return res.status(404).json({ error: 'Not found' });
  res.status(204).send();
});

app.get('/stress', (req, res) => {
  simulateWork(50);
  const result = Array.from({ length: 1000 }, (_, i) => i * Math.random());
  res.json({ computed: result.length, message: 'stress complete' });
});

const PORT = process.env.PORT || 3000;
app.listen(PORT, () => console.log('Demo app listening on port ' + PORT));
