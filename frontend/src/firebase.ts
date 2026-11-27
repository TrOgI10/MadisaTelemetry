import { initializeApp } from 'firebase/app'
import { getFirestore } from 'firebase/firestore'
import { getAuth } from 'firebase/auth'

export const firebaseConfig = {
  apiKey: import.meta.env.VITE_FIREBASE_API_KEY || "AIzaSyBwlTLtaMVHfa-vimSjUGyNfLUudImPzeU",
  authDomain: import.meta.env.VITE_FIREBASE_AUTH_DOMAIN || "loho-3ca05.firebaseapp.com",
  databaseURL: import.meta.env.VITE_FIREBASE_DATABASE_URL || "https://loho-3ca05.firebaseio.com",
  projectId: import.meta.env.VITE_FIREBASE_PROJECT_ID || "loho-3ca05",
  storageBucket: import.meta.env.VITE_FIREBASE_STORAGE_BUCKET || "loho-3ca05.firebasestorage.app",
  messagingSenderId: import.meta.env.VITE_FIREBASE_MESSAGING_SENDER_ID || "151706914027",
  appId: import.meta.env.VITE_FIREBASE_APP_ID || "1:151706914027:web:ac0d694201315a018f42ae",
  measurementId: import.meta.env.VITE_FIREBASE_MEASUREMENT_ID || "G-GP0FXQTNYB"
};

const app = initializeApp(firebaseConfig)
export const db = getFirestore(app)
export const auth = getAuth(app)
