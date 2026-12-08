# The owner's goal

I run a small repair workshop and I want a plain web app to replace the whiteboard and the
spreadsheet. Staff sign in with email and password. There are four things to keep track of:

- **Customers**: name, phone, email, notes.
- **Vehicles**: belongs to a customer; registration, make, model, year.
- **Jobs**: belongs to a vehicle; description, status (booked, in progress, waiting for parts,
  done), assigned staff member, booked date.
- **Invoices**: belongs to a job; line items, total, status (draft, sent, paid).

For each one I need a list I can search, a page for one record, and create, edit and delete.
Deleting a customer who has vehicles should be refused with a clear message, and the same down
the chain. Only signed-in staff see anything.

Nothing here is new or clever, and I do not want it to be. I want the four parts to look and
behave like one app written by one person. Show me a walkthrough with a screenshot of every
screen and I will tell you whether it is right.
