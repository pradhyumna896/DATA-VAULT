-- Sample database initialization script for devops_backup_db
-- Executed automatically by the official PostgreSQL image on first volume initialization.

CREATE TABLE IF NOT EXISTS students (
    id SERIAL PRIMARY KEY,
    name VARCHAR(100) NOT NULL,
    email VARCHAR(150) UNIQUE NOT NULL,
    department VARCHAR(100) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

INSERT INTO students (name, email, department) VALUES
    ('Aarav Sharma', 'aarav.sharma@example.edu', 'Computer Science'),
    ('Priya Nair', 'priya.nair@example.edu', 'Information Technology'),
    ('Rohan Kulkarni', 'rohan.kulkarni@example.edu', 'DevOps Engineering'),
    ('Ananya Verma', 'ananya.verma@example.edu', 'Cloud Computing'),
    ('Vikram Patel', 'vikram.patel@example.edu', 'Cybersecurity'),
    ('Meera Iyer', 'meera.iyer@example.edu', 'Data Engineering'),
    ('Siddharth Rao', 'siddharth.rao@example.edu', 'Computer Science'),
    ('Neha Deshmukh', 'neha.deshmukh@example.edu', 'Software Engineering'),
    ('Karthik Menon', 'karthik.menon@example.edu', 'Site Reliability'),
    ('Divya Joshi', 'divya.joshi@example.edu', 'Information Technology')
ON CONFLICT (email) DO NOTHING;
