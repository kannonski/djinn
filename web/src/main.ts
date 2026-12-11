import './app.css';
import './phone.css';
import { mount } from 'svelte';
import App from './components/App.svelte';
import { connect } from './lib/live.svelte';
import './lib/drag';

mount(App, { target: document.body });
connect();
if ('serviceWorker' in navigator) navigator.serviceWorker.register('/sw.js').catch(() => {});
